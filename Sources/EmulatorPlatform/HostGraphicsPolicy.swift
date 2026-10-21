import Foundation
import EmulatorCore

/// Enables the hardware ANGLE/Metal path only for an engine distribution that
/// declares the explicit EGL loader patch. Older engine packages keep their
/// existing behavior; an invalid declaration fails instead of selecting a CPU
/// renderer or changing process-global graphics settings.
public enum HostGraphicsPolicy {
    public static func environment(renderer: String, engineDirectory: URL) throws -> [String: String] {
        #if os(macOS) && arch(arm64)
        guard renderer == "host" else { return [:] }
        let marker = engineDirectory.appendingPathComponent("lib64/meomeo-angle-metal.json")
        guard FileManager.default.fileExists(atPath: marker.path) else { return [:] }
        let declaration = try JSONDecoder().decode(Declaration.self, from: Data(contentsOf: marker))
        guard declaration.schema == "meomeoplayer.angle-metal-loader.v1",
              declaration.backend == "angle-metal" else {
            throw OrbitError.message("The Host GPU compatibility declaration is invalid. Reinstall the MeoMeo Android system.")
        }
        let directory = engineDirectory.appendingPathComponent("lib64/gles_angle", isDirectory: true)
        let egl = directory.appendingPathComponent("libEGL.dylib")
        let gles = directory.appendingPathComponent("libGLESv2.dylib")
        for library in [egl, gles] {
            let values = try library.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw OrbitError.message("The hardware ANGLE library is missing or invalid: \(library.lastPathComponent)")
            }
        }
        return [
            "ANDROID_EGL_ON_EGL": "1",
            "ANGLE_DEFAULT_PLATFORM": "metal",
            "ANDROID_EGL_LIB": egl.path,
            "ANDROID_GLESv2_LIB": gles.path
        ]
        #else
        return [:]
        #endif
    }

    private struct Declaration: Decodable {
        let schema: String
        let backend: String
    }
}
