import CryptoKit
import Foundation
import EmulatorCore

/// Selects the verified host rendering path and the narrow guest OpenGL ES
/// identity override supported by the MeoMeo engine.
///
/// Host ANGLE/Metal controls how frames are rendered on the Mac. A guest GPU
/// profile changes only the two GL strings returned at the gfxstream
/// render-control boundary; it does not claim to change GL_VERSION,
/// extensions, limits, Vulkan properties, or attestation state.
public enum HostGraphicsPolicy {
    public static let guestRendererEnvironmentKey = "MEOMEOPLAYER_GUEST_GPU_RENDERER"
    public static let guestVendorEnvironmentKey = "MEOMEOPLAYER_GUEST_GPU_VENDOR"
    /// The package allowlist is consumed by the scoped native identity
    /// implementation. It is deliberately separate from the renderer/vendor
    /// values so an older engine cannot mistake a target list for a global
    /// override.
    public static let guestTargetPackagesEnvironmentKey = "MEOMEOPLAYER_GUEST_GPU_TARGET_PACKAGES"
    public static let guestIdentityScopeEnvironmentKey = "MEOMEOPLAYER_GUEST_GPU_IDENTITY_SCOPE"
    public static let guestIdentityScopeValue = "android-package-list"
    public static let scopedGPUModelMarkerRelativePath = "lib64/meomeo-gpu-model-scope.json"
    public static let scopedGPUModelMarkerSchema = "meomeoplayer.gpu-model-scope.v1"

    /// Compatibility entry point for callers that have not yet loaded a
    /// profile. New runtime launches should pass the selected profile to the
    /// overload below so inherited identity variables are masked explicitly.
    public static func environment(
        renderer: String,
        engineDirectory: URL
    ) throws -> [String: String] {
        try environment(
            renderer: renderer,
            gpuProfile: GuestGPUProfile(),
            engineDirectory: engineDirectory
        )
    }

    /// Returns only validated process environment values for the host and
    /// guest graphics boundaries. Automatic and an untargeted legacy profile
    /// clear all scoped/legacy keys so a parent process cannot leak a stale
    /// profile into a native launch. They never emit a non-empty identity
    /// override. A targeted profile is rejected unless the installed engine
    /// declares the new package-scoped capability.
    public static func environment(
        renderer: String,
        gpuProfile: GuestGPUProfile,
        engineDirectory: URL,
        managedSystemRoot: URL? = nil,
        imageDirectory: URL? = nil
    ) throws -> [String: String] {
        let activation = try gpuProfile.validatedActivation()

        #if os(macOS) && arch(arm64)
        if case let .targeted(packages, override) = activation {
            guard renderer == "host" else {
                throw OrbitError.message(
                    "A custom guest GPU model requires the Host GPU backend. Choose Host GPU in Performance before starting Android."
                )
            }

            // An explicit guest identity is safe only when this package
            // declares both the verified ANGLE/Metal loader and the gfxstream
            // boundary patch. Do not launch while silently ignoring a profile.
            var values = try angleEnvironment(
                renderer: renderer,
                engineDirectory: engineDirectory,
                requireDeclaration: true
            )
            try validateScopedGPUModelEngine(engineDirectory: engineDirectory)
            guard let managedSystemRoot, let imageDirectory else {
                throw OrbitError.message(
                    "The selected Android system could not be verified for this GPU profile. The package or image binding was not supplied. Choose Actual Host GPU or install the updated system."
                )
            }
            do {
                _ = try GuestGPUProcessMetadataCapability.validate(
                    packageRoot: managedSystemRoot,
                    imageDirectory: imageDirectory
                )
            } catch {
                throw OrbitError.message(error.localizedDescription)
            }
            values[guestRendererEnvironmentKey] = override.renderer
            // An empty vendor clears inherited state and lets the engine keep
            // its native vendor string.
            values[guestVendorEnvironmentKey] = override.vendor ?? ""
            values[guestTargetPackagesEnvironmentKey] = packages.joined(separator: ":")
            values[guestIdentityScopeEnvironmentKey] = guestIdentityScopeValue
            return values
        }

        var values = try angleEnvironment(
            renderer: renderer,
            engineDirectory: engineDirectory,
            requireDeclaration: false
        )
        values.merge(clearGuestIdentityEnvironment()) { _, selected in selected }
        return values
        #else
        if activation.isTargeted {
            throw OrbitError.message(
                "Targeted guest GPU models require the supported Apple-silicon Host GPU runtime."
            )
        }
        return clearGuestIdentityEnvironment()
        #endif
    }

    private static func clearGuestIdentityEnvironment() -> [String: String] {
        [
            guestRendererEnvironmentKey: "",
            guestVendorEnvironmentKey: "",
            guestTargetPackagesEnvironmentKey: "",
            guestIdentityScopeEnvironmentKey: ""
        ]
    }

    #if os(macOS) && arch(arm64)
    private static func angleEnvironment(
        renderer: String,
        engineDirectory: URL,
        requireDeclaration: Bool
    ) throws -> [String: String] {
        guard renderer == "host" else { return [:] }

        let marker = engineDirectory.appendingPathComponent("lib64/meomeo-angle-metal.json")
        guard FileManager.default.fileExists(atPath: marker.path) else {
            if requireDeclaration {
                throw OrbitError.message(
                    "The installed Android engine has no verified Host GPU compatibility declaration. Reinstall the MeoMeo Android system before selecting a guest GPU model."
                )
            }
            return [:]
        }
        guard isRegularNonSymlinkFile(marker) else {
            throw OrbitError.message(
                "The Host GPU compatibility declaration is not a regular file. Reinstall the MeoMeo Android system."
            )
        }

        let declaration: ANGLEDeclaration
        do {
            declaration = try JSONDecoder().decode(
                ANGLEDeclaration.self,
                from: Data(contentsOf: marker)
            )
        } catch {
            throw OrbitError.message(
                "The Host GPU compatibility declaration is unreadable. Reinstall the MeoMeo Android system."
            )
        }
        guard declaration.schema == "meomeoplayer.angle-metal-loader.v1",
              declaration.backend == "angle-metal" else {
            throw OrbitError.message(
                "The Host GPU compatibility declaration is invalid. Reinstall the MeoMeo Android system."
            )
        }

        let directory = engineDirectory.appendingPathComponent("lib64/gles_angle", isDirectory: true)
        let egl = directory.appendingPathComponent("libEGL.dylib")
        let gles = directory.appendingPathComponent("libGLESv2.dylib")
        for library in [egl, gles] {
            guard isRegularNonSymlinkFile(library) else {
                throw OrbitError.message(
                    "The hardware ANGLE library is missing or invalid: \(library.lastPathComponent)"
                )
            }
        }
        return [
            "ANDROID_EGL_ON_EGL": "1",
            "ANGLE_DEFAULT_PLATFORM": "metal",
            "ANDROID_EGL_LIB": egl.path,
            "ANDROID_GLESv2_LIB": gles.path
        ]
    }

    @discardableResult
    private static func validateGPUModelEngine(engineDirectory: URL) throws -> GPUModelDeclaration {
        let marker = engineDirectory.appendingPathComponent("lib64/meomeo-gpu-model.json")
        guard FileManager.default.fileExists(atPath: marker.path),
              isRegularNonSymlinkFile(marker) else {
            throw OrbitError.message(
                "This Android engine does not support guest GPU model profiles. Install an updated MeoMeo Android system, or choose Actual Host GPU."
            )
        }

        let declaration: GPUModelDeclaration
        do {
            declaration = try JSONDecoder().decode(
                GPUModelDeclaration.self,
                from: Data(contentsOf: marker)
            )
        } catch {
            throw OrbitError.message(
                "The guest GPU model capability declaration is invalid. Install an updated MeoMeo Android system, or choose Actual Host GPU."
            )
        }
        guard declaration.schema == "meomeoplayer.gpu-model.v1",
              declaration.backend == "gfxstream",
              Set(declaration.overrides) == Set(["GL_RENDERER", "GL_VENDOR"]),
              declaration.overrides.count == 2,
              declaration.library.path == "lib64/libgfxstream_backend.dylib" else {
            throw OrbitError.message(
                "This Android engine does not support guest GPU model profiles. Install an updated MeoMeo Android system, or choose Actual Host GPU."
            )
        }
        try verifyLibrary(declaration.library, below: engineDirectory)
        return declaration
    }

    /// The old GPU0041 marker proves only that a backend can replace two GL
    /// strings. It says nothing about which Android process receives them.
    /// Keep this separate marker and bind it to the same verified backend
    /// declaration before exposing a package-scoped environment.
    private static func validateScopedGPUModelEngine(engineDirectory: URL) throws {
        let base = try validateGPUModelEngine(engineDirectory: engineDirectory)
        let marker = engineDirectory.appendingPathComponent(scopedGPUModelMarkerRelativePath)
        guard FileManager.default.fileExists(atPath: marker.path),
              isRegularNonSymlinkFile(marker) else {
            throw OrbitError.message(
                "This Android engine does not declare package-scoped guest GPU identity. Install an updated MeoMeo Android system, or clear the target application list."
            )
        }

        let declaration: ScopedGPUModelDeclaration
        do {
            declaration = try JSONDecoder().decode(
                ScopedGPUModelDeclaration.self,
                from: Data(contentsOf: marker)
            )
        } catch {
            throw OrbitError.message(
                "The package-scoped guest GPU identity declaration is unreadable. Install an updated MeoMeo Android system."
            )
        }

        let baseHash = base.library.sha256.lowercased()
        guard declaration.schema == scopedGPUModelMarkerSchema,
              declaration.backend == "gfxstream",
              declaration.scope == guestIdentityScopeValue,
              declaration.targetPackagesEnvironment == guestTargetPackagesEnvironmentKey,
              declaration.identityScopeEnvironment == guestIdentityScopeEnvironmentKey,
              declaration.rendererEnvironment == guestRendererEnvironmentKey,
              declaration.vendorEnvironment == guestVendorEnvironmentKey,
              declaration.maxTargetPackages == GuestGPUProfile.maxTargetPackageCount,
              declaration.maxTargetPackageListBytes == GuestGPUProfile.maxTargetPackageListBytes,
              declaration.library.path == base.library.path,
              declaration.library.sha256.lowercased() == baseHash else {
            throw OrbitError.message(
                "The package-scoped guest GPU identity declaration is incompatible with the verified backend. Install an updated MeoMeo Android system."
            )
        }
        try verifyLibrary(declaration.library, below: engineDirectory)
    }

    private struct ANGLEDeclaration: Decodable {
        let schema: String
        let backend: String
    }

    private struct GPUModelDeclaration: Decodable {
        let schema: String
        let backend: String
        let overrides: [String]
        let library: Library

        struct Library: Decodable {
            let path: String
            let sha256: String
        }
    }

    private struct ScopedGPUModelDeclaration: Decodable {
        let schema: String
        let backend: String
        let scope: String
        let targetPackagesEnvironment: String
        let identityScopeEnvironment: String
        let rendererEnvironment: String
        let vendorEnvironment: String
        let maxTargetPackages: Int
        let maxTargetPackageListBytes: Int
        let library: GPUModelDeclaration.Library

        private enum CodingKeys: String, CodingKey {
            case schema
            case backend
            case scope
            case targetPackagesEnvironment = "target_packages_environment"
            case identityScopeEnvironment = "identity_scope_environment"
            case rendererEnvironment = "renderer_environment"
            case vendorEnvironment = "vendor_environment"
            case maxTargetPackages = "max_target_packages"
            case maxTargetPackageListBytes = "max_target_package_list_bytes"
            case library
        }
    }

    private static func verifyLibrary(
        _ library: GPUModelDeclaration.Library,
        below root: URL
    ) throws {
        let sha256 = library.sha256.lowercased()
        guard sha256.count == 64,
              sha256.utf8.allSatisfy({
                  ($0 >= 48 && $0 <= 57) ||
                  ($0 >= 97 && $0 <= 102)
              }) else {
            throw OrbitError.message(
                "The guest GPU model capability declaration has an invalid library hash. Install an updated MeoMeo Android system, or choose Actual Host GPU."
            )
        }

        let libraryURL = root.appendingPathComponent(library.path).standardizedFileURL
        let rootURL = root.standardizedFileURL.resolvingSymlinksInPath()
        let resolvedLibraryURL = libraryURL.resolvingSymlinksInPath()
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard resolvedLibraryURL.path.hasPrefix(rootPrefix),
              isRegularNonSymlinkFile(libraryURL),
              let actual = streamedSHA256(of: resolvedLibraryURL),
              actual == sha256 else {
            throw OrbitError.message(
                "The guest GPU model engine library failed verification. Install an updated MeoMeo Android system, or choose Actual Host GPU."
            )
        }
    }

    private static func streamedSHA256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            return try BoundedFileSHA256.hexDigest(from: handle)
        } catch {
            return nil
        }
    }

    private static func isRegularNonSymlinkFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            return false
        }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }
    #endif
}
