import CryptoKit
import EmulatorCore
import Foundation

/// Content identity for the managed Android distribution used by a runtime
/// session.  A session stores this alongside the AVD paths so a later launch
/// cannot silently attach the same userdata to a different engine, ADB, or
/// system image.
///
/// `imageSHA256` is the digest of the verified image inventory (the ordered
/// path/kind/size/hash records in `system.json`).  The loader has already
/// streamed and verified every image file, so hashing the inventory avoids a
/// second multi-gigabyte read while still binding the identity to all image
/// content hashes.
public struct AndroidRuntimeDistributionIdentity: Codable, Equatable, Sendable {
    public let releaseID: String
    public let manifestSHA256: String
    public let engineSHA256: String
    public let adbSHA256: String
    public let imageSHA256: String
    /// Loader-derived capability. This is false for legacy session metadata
    /// and for managed packages that have not passed production rollout.
    public let nativeIOSurfaceTransportVerified: Bool
    /// Loader-derived host input contract. Old session records decode to the
    /// stock topology and cannot opt into mixed input by themselves.
    public let inputDeviceContract: AndroidRuntimeInputDeviceContract
    /// The package root is persisted as a path binding, not used as a claim
    /// about the distribution.  It is optional for old/future records whose
    /// loader supplied the five content hashes only.
    public let packageRoot: URL?

    public init(
        releaseID: String,
        manifestSHA256: String,
        engineSHA256: String,
        adbSHA256: String,
        imageSHA256: String,
        packageRoot: URL? = nil,
        nativeIOSurfaceTransportVerified: Bool = false,
        inputDeviceContract: AndroidRuntimeInputDeviceContract = .stock
    ) {
        self.releaseID = releaseID
        self.manifestSHA256 = manifestSHA256.lowercased()
        self.engineSHA256 = engineSHA256.lowercased()
        self.adbSHA256 = adbSHA256.lowercased()
        self.imageSHA256 = imageSHA256.lowercased()
        self.packageRoot = packageRoot?.standardizedFileURL
        self.nativeIOSurfaceTransportVerified = nativeIOSurfaceTransportVerified
        self.inputDeviceContract = inputDeviceContract
    }

    private enum CodingKeys: String, CodingKey {
        case releaseID = "release_id"
        case manifestSHA256 = "manifest_sha256"
        case engineSHA256 = "engine_sha256"
        case adbSHA256 = "adb_sha256"
        case imageSHA256 = "image_sha256"
        case packageRoot = "package_root"
        case nativeIOSurfaceTransportVerified = "native_iosurface_transport_verified"
        case inputDeviceContract = "input_device_contract"
    }

    /// Session metadata predates the native transport capability field. A
    /// missing field must never opt an old session into native transport.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            releaseID: try container.decode(String.self, forKey: .releaseID),
            manifestSHA256: try container.decode(String.self, forKey: .manifestSHA256),
            engineSHA256: try container.decode(String.self, forKey: .engineSHA256),
            adbSHA256: try container.decode(String.self, forKey: .adbSHA256),
            imageSHA256: try container.decode(String.self, forKey: .imageSHA256),
            packageRoot: try container.decodeIfPresent(URL.self, forKey: .packageRoot),
            nativeIOSurfaceTransportVerified: try container.decodeIfPresent(
                Bool.self,
                forKey: .nativeIOSurfaceTransportVerified
            ) ?? false,
            inputDeviceContract: try container.decodeIfPresent(
                AndroidRuntimeInputDeviceContract.self,
                forKey: .inputDeviceContract
            ) ?? .stock
        )
    }
}

public extension VerifiedManagedAndroidSystem {
    /// Produce the runtime binding from a loader-verified managed package.
    /// The loader validates the manifest inventory before this property can be
    /// used.  Missing files are represented by an empty digest only to keep
    /// the property non-throwing for UI inspection; AndroidRuntime rejects an
    /// empty or mismatching binding before it rewrites an AVD configuration.
    var runtimeDistributionIdentity: AndroidRuntimeDistributionIdentity {
        AndroidRuntimeDistributionIdentity(
            releaseID: releaseID,
            manifestSHA256: manifestSHA256,
            engineSHA256: engineSHA256,
            // `ManagedAndroidSystem.load` has already hashed and validated the
            // complete inventory, including this exact regular-file entry.
            // Reusing the loader's digest keeps SwiftUI availability checks
            // metadata-only and avoids reopening a potentially large tool.
            adbSHA256: manifest.files.first {
                $0.path == "platform-tools/adb" && $0.kind == .regular
            }?.sha256.lowercased() ?? "",
            imageSHA256: Self.imageInventorySHA256(
                manifest: manifest,
                imageDirectory: image.directory,
                root: root
            ),
            packageRoot: packageRoot,
            nativeIOSurfaceTransportVerified: nativeIOSurfaceTransportVerified,
            inputDeviceContract: inputDeviceContract
        )
    }

    private static func imageInventorySHA256(
        manifest: ManagedAndroidSystemManifest,
        imageDirectory: URL,
        root: URL
    ) -> String {
        let relativeImageDirectory: String = {
            let rootPath = root.standardizedFileURL.path
            let imagePath = imageDirectory.standardizedFileURL.path
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            return imagePath.hasPrefix(prefix) ? String(imagePath.dropFirst(prefix.count)) : imagePath
        }()
        let prefix = relativeImageDirectory.hasSuffix("/") ? relativeImageDirectory : relativeImageDirectory + "/"
        let records = manifest.files
            .filter { $0.path == relativeImageDirectory || $0.path.hasPrefix(prefix) }
            .sorted { $0.path < $1.path }
            .map { entry in
                [
                    entry.path,
                    entry.kind.rawValue,
                    String(entry.size),
                    entry.sha256.lowercased(),
                    entry.target ?? ""
                ].joined(separator: "\u{1f}")
            }
            .joined(separator: "\n")
        return SHA256.hash(data: Data(records.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
