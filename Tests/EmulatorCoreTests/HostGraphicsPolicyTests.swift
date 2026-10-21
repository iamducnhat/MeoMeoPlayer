import Foundation
import XCTest
@testable import EmulatorPlatform

final class HostGraphicsPolicyTests: XCTestCase {
    func testUnpatchedEngineKeepsExistingPolicy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertEqual(try HostGraphicsPolicy.environment(renderer: "host", engineDirectory: root), [:])
    }

    #if os(macOS) && arch(arm64)
    func testPatchedHostSelectsMetalWithoutSoftwareFallback() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = try HostGraphicsPolicy.environment(renderer: "host", engineDirectory: root)
        XCTAssertEqual(environment["ANDROID_EGL_ON_EGL"], "1")
        XCTAssertEqual(environment["ANGLE_DEFAULT_PLATFORM"], "metal")
        XCTAssertEqual(environment["ANDROID_EGL_LIB"], root.appendingPathComponent("lib64/gles_angle/libEGL.dylib").path)
        XCTAssertEqual(environment.count, 4)
        XCTAssertEqual(try HostGraphicsPolicy.environment(renderer: "swiftshader", engineDirectory: root), [:])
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

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("lib64/gles_angle")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{\"schema\":\"meomeoplayer.angle-metal-loader.v1\",\"backend\":\"angle-metal\"}".utf8)
            .write(to: root.appendingPathComponent("lib64/meomeo-angle-metal.json"))
        for name in ["libEGL.dylib", "libGLESv2.dylib"] { try Data([0]).write(to: directory.appendingPathComponent(name)) }
        return root
    }
    #endif
}
