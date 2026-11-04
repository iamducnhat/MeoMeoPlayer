import Foundation
import CryptoKit
import XCTest
@testable import EmulatorCore
@testable import EmulatorPlatform

final class HostGraphicsPolicyTests: XCTestCase {
    func testUnpatchedEngineKeepsExistingPolicy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertEqual(
            try HostGraphicsPolicy.environment(renderer: "host", engineDirectory: root),
            [
                HostGraphicsPolicy.guestRendererEnvironmentKey: "",
                HostGraphicsPolicy.guestVendorEnvironmentKey: "",
                HostGraphicsPolicy.guestTargetPackagesEnvironmentKey: "",
                HostGraphicsPolicy.guestIdentityScopeEnvironmentKey: ""
            ]
        )
    }

    func testAutomaticTargetPreferencesNeverEmitScopedIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let profile = GuestGPUProfile(targetPackages: ["com.example.game"])
        XCTAssertEqual(
            try HostGraphicsPolicy.environment(
                renderer: "host",
                gpuProfile: profile,
                engineDirectory: root
            ),
            [
                HostGraphicsPolicy.guestRendererEnvironmentKey: "",
                HostGraphicsPolicy.guestVendorEnvironmentKey: "",
                HostGraphicsPolicy.guestTargetPackagesEnvironmentKey: "",
                HostGraphicsPolicy.guestIdentityScopeEnvironmentKey: ""
            ]
        )
    }

    #if os(macOS) && arch(arm64)
    func testPatchedHostSelectsMetalWithoutSoftwareFallback() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = try HostGraphicsPolicy.environment(renderer: "host", engineDirectory: root)
        XCTAssertEqual(environment["ANDROID_EGL_ON_EGL"], "1")
        XCTAssertEqual(environment["ANGLE_DEFAULT_PLATFORM"], "metal")
        XCTAssertEqual(environment["ANDROID_EGL_LIB"], root.appendingPathComponent("lib64/gles_angle/libEGL.dylib").path)
        XCTAssertEqual(environment[HostGraphicsPolicy.guestRendererEnvironmentKey], "")
        XCTAssertEqual(environment[HostGraphicsPolicy.guestVendorEnvironmentKey], "")
        XCTAssertEqual(environment[HostGraphicsPolicy.guestTargetPackagesEnvironmentKey], "")
        XCTAssertEqual(environment[HostGraphicsPolicy.guestIdentityScopeEnvironmentKey], "")
        XCTAssertEqual(environment.count, 8)
        XCTAssertEqual(
            try HostGraphicsPolicy.environment(renderer: "swiftshader", engineDirectory: root),
            [
                HostGraphicsPolicy.guestRendererEnvironmentKey: "",
                HostGraphicsPolicy.guestVendorEnvironmentKey: "",
                HostGraphicsPolicy.guestTargetPackagesEnvironmentKey: "",
                HostGraphicsPolicy.guestIdentityScopeEnvironmentKey: ""
            ]
        )
    }

    func testExplicitProfileSelectsOnlyValidatedGuestStrings() throws {
        let root = try fixture(includeScoped: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try GuestGPUProcessMetadataTestFixture.install(in: root)
        let profile = GuestGPUProfile(
            mode: .ultra,
            presetID: "adreno_850",
            targetPackages: ["com.example.game", "com.example.tools"]
        )
        let environment = try HostGraphicsPolicy.environment(
            renderer: "host",
            gpuProfile: profile,
            engineDirectory: root,
            managedSystemRoot: root,
            imageDirectory: root.appendingPathComponent(GuestGPUProcessMetadataCapability.expectedImagePath)
        )
        XCTAssertEqual(environment[HostGraphicsPolicy.guestRendererEnvironmentKey], "Adreno (TM) 850")
        XCTAssertEqual(environment[HostGraphicsPolicy.guestVendorEnvironmentKey], "Qualcomm")
        XCTAssertEqual(
            environment[HostGraphicsPolicy.guestTargetPackagesEnvironmentKey],
            "com.example.game:com.example.tools"
        )
        XCTAssertEqual(
            environment[HostGraphicsPolicy.guestIdentityScopeEnvironmentKey],
            HostGraphicsPolicy.guestIdentityScopeValue
        )
        XCTAssertEqual(environment["ANGLE_DEFAULT_PLATFORM"], "metal")
        XCTAssertNil(environment["MEOMEOPLAYER_GUEST_GPU_VERSION"])
    }

    func testExplicitProfileRequiresVerifiedEngineMarker() throws {
        let root = try fixture(includeGPUModel: false, includeScoped: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = GuestGPUProfile(
            mode: .high,
            presetID: "adreno_740",
            targetPackages: ["com.example.game"]
        )
        XCTAssertThrowsError(
            try HostGraphicsPolicy.environment(
                renderer: "host",
                gpuProfile: profile,
                engineDirectory: root
            )
        )
    }

    func testExplicitProfileRequiresHostBackend() throws {
        let root = try fixture(includeScoped: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = GuestGPUProfile(
            mode: .high,
            presetID: "adreno_740",
            targetPackages: ["com.example.game"]
        )
        XCTAssertThrowsError(
            try HostGraphicsPolicy.environment(
                renderer: "swiftshader",
                gpuProfile: profile,
                engineDirectory: root
            )
        )
    }

    func testTamperedBackendLibraryFailsHashVerification() throws {
        let root = try fixture(includeScoped: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([9, 8, 7]).write(
            to: root.appendingPathComponent("lib64/libgfxstream_backend.dylib"),
            options: [.atomic]
        )
        let profile = GuestGPUProfile(
            mode: .high,
            presetID: "adreno_740",
            targetPackages: ["com.example.game"]
        )
        XCTAssertThrowsError(
            try HostGraphicsPolicy.environment(
                renderer: "host",
                gpuProfile: profile,
                engineDirectory: root
            )
        )
    }

    func testCustomProfileWithEmptyVendorClearsInheritedVendor() throws {
        let root = try fixture(includeScoped: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try GuestGPUProcessMetadataTestFixture.install(in: root)
        let profile = GuestGPUProfile(
            mode: .custom,
            customRenderer: "Meo Custom GLES",
            customVendor: nil,
            targetPackages: ["com.example.game"]
        )
        let environment = try HostGraphicsPolicy.environment(
            renderer: "host",
            gpuProfile: profile,
            engineDirectory: root,
            managedSystemRoot: root,
            imageDirectory: root.appendingPathComponent(GuestGPUProcessMetadataCapability.expectedImagePath)
        )
        XCTAssertEqual(environment[HostGraphicsPolicy.guestRendererEnvironmentKey], "Meo Custom GLES")
        XCTAssertEqual(environment[HostGraphicsPolicy.guestVendorEnvironmentKey], "")
    }

    func testUntargetedLegacyProfileNeverEmitsGlobalIdentity() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = GuestGPUProfile(mode: .ultra, presetID: "adreno_850")
        let environment = try HostGraphicsPolicy.environment(
            renderer: "host",
            gpuProfile: profile,
            engineDirectory: root
        )
        XCTAssertEqual(environment[HostGraphicsPolicy.guestRendererEnvironmentKey], "")
        XCTAssertEqual(environment[HostGraphicsPolicy.guestVendorEnvironmentKey], "")
        XCTAssertEqual(environment[HostGraphicsPolicy.guestTargetPackagesEnvironmentKey], "")
        XCTAssertEqual(environment[HostGraphicsPolicy.guestIdentityScopeEnvironmentKey], "")
    }

    func testTargetedProfileRequiresNewScopedCapabilityMarker() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = GuestGPUProfile(
            mode: .high,
            presetID: "adreno_740",
            targetPackages: ["com.example.game"]
        )
        XCTAssertThrowsError(
            try HostGraphicsPolicy.environment(
                renderer: "host",
                gpuProfile: profile,
                engineDirectory: root
            )
        )
    }

    func testTargetedProfileRequiresManagedGuestBinding() throws {
        let root = try fixture(includeScoped: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = GuestGPUProfile(
            mode: .high,
            presetID: "adreno_740",
            targetPackages: ["com.example.game"]
        )
        XCTAssertThrowsError(
            try HostGraphicsPolicy.environment(
                renderer: "host",
                gpuProfile: profile,
                engineDirectory: root
            )
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("selected Android system could not be verified"), error.localizedDescription)
        }
    }

    func testScopedMarkerRequiresExactIdentityScopeEnvironment() throws {
        let root = try fixture(includeScoped: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("lib64/meomeo-gpu-model-scope.json")
        let original = try String(contentsOf: marker, encoding: .utf8)
        let profile = GuestGPUProfile(
            mode: .high,
            presetID: "adreno_740",
            targetPackages: ["com.example.game"]
        )
        try original.replacingOccurrences(
            of: "\"identity_scope_environment\": \"\(HostGraphicsPolicy.guestIdentityScopeEnvironmentKey)\",",
            with: ""
        ).data(using: .utf8)!.write(to: marker, options: .atomic)
        XCTAssertThrowsError(
            try HostGraphicsPolicy.environment(
                renderer: "host",
                gpuProfile: profile,
                engineDirectory: root
            )
        )
        try original.replacingOccurrences(
            of: HostGraphicsPolicy.guestIdentityScopeEnvironmentKey,
            with: "MEOMEOPLAYER_WRONG_SCOPE"
        ).data(using: .utf8)!.write(to: marker, options: .atomic)
        XCTAssertThrowsError(
            try HostGraphicsPolicy.environment(
                renderer: "host",
                gpuProfile: profile,
                engineDirectory: root
            )
        )
    }

    func testMissingOrSymlinkedLibraryRejectsPatchedEngine() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("lib64/gles_angle/libEGL.dylib")
        try FileManager.default.removeItem(at: library)
        XCTAssertThrowsError(try HostGraphicsPolicy.environment(renderer: "host", engineDirectory: root))
        try FileManager.default.createSymbolicLink(at: library, withDestinationURL: URL(fileURLWithPath: "/usr/lib/libSystem.B.dylib"))
        XCTAssertThrowsError(try HostGraphicsPolicy.environment(renderer: "host", engineDirectory: root))
    }

    private func fixture(
        includeGPUModel: Bool = true,
        includeScoped: Bool = false
    ) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let lib64 = root.appendingPathComponent("lib64")
        let directory = lib64.appendingPathComponent("gles_angle")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{\"schema\":\"meomeoplayer.angle-metal-loader.v1\",\"backend\":\"angle-metal\"}".utf8)
            .write(to: lib64.appendingPathComponent("meomeo-angle-metal.json"))
        for name in ["libEGL.dylib", "libGLESv2.dylib"] { try Data([0]).write(to: directory.appendingPathComponent(name)) }
        if includeGPUModel {
            let library = lib64.appendingPathComponent("libgfxstream_backend.dylib")
            let bytes = Data([1, 2, 3, 4])
            try bytes.write(to: library)
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let marker = """
            {
              \"schema\": \"meomeoplayer.gpu-model.v1\",
              \"backend\": \"gfxstream\",
              \"overrides\": [\"GL_RENDERER\", \"GL_VENDOR\"],
              \"library\": {
                \"path\": \"lib64/libgfxstream_backend.dylib\",
                \"sha256\": \"\(hash)\"
              }
            }
            """
            try Data(marker.utf8).write(to: lib64.appendingPathComponent("meomeo-gpu-model.json"))
            if includeScoped {
                let scopedMarker = """
                {
                  "schema": "\(HostGraphicsPolicy.scopedGPUModelMarkerSchema)",
                  "backend": "gfxstream",
                  "scope": "\(HostGraphicsPolicy.guestIdentityScopeValue)",
                  "target_packages_environment": "\(HostGraphicsPolicy.guestTargetPackagesEnvironmentKey)",
                  "identity_scope_environment": "\(HostGraphicsPolicy.guestIdentityScopeEnvironmentKey)",
                  "renderer_environment": "\(HostGraphicsPolicy.guestRendererEnvironmentKey)",
                  "vendor_environment": "\(HostGraphicsPolicy.guestVendorEnvironmentKey)",
                  "max_target_packages": \(GuestGPUProfile.maxTargetPackageCount),
                  "max_target_package_list_bytes": \(GuestGPUProfile.maxTargetPackageListBytes),
                  "library": {
                    "path": "lib64/libgfxstream_backend.dylib",
                    "sha256": "\(hash)"
                  }
                }
                """
                try Data(scopedMarker.utf8).write(
                    to: lib64.appendingPathComponent("meomeo-gpu-model-scope.json")
                )
            }
        }
        return root
    }
    #endif
}
