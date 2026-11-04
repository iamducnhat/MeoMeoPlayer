// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MeoMeoPlayer",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "EmulatorCore", targets: ["EmulatorCore"]),
        .library(name: "EmulatorPlatform", targets: ["EmulatorPlatform"]),
        .library(name: "EmulatorNative", targets: ["EmulatorNative"]),
        .executable(name: "MeoMeoPlayer", targets: ["OrbitApp"]),
        .executable(name: "MeoMeoRuntime", targets: ["NativeRuntimeCLI"])
    ],
    targets: [
        .target(name: "EmulatorCore"),
        .target(name: "CMeoMeoSurfaceTransport", path: "NativeRuntime/FrameTransport", exclude: ["tests"], publicHeadersPath: "include", linkerSettings: [
            .linkedFramework("IOSurface"),
            .linkedFramework("CoreFoundation"),
            .linkedLibrary("bsm"),
            .linkedLibrary("proc")
        ]),
        .target(name: "EmulatorPlatform", dependencies: ["EmulatorCore", "CMeoMeoSurfaceTransport"]),
        .target(name: "EmulatorNative", exclude: ["API.md"]),
        .executableTarget(name: "NativeRuntimeCLI", dependencies: ["EmulatorNative", "EmulatorPlatform", "EmulatorCore"]),
        .executableTarget(name: "OrbitApp", dependencies: ["EmulatorCore", "EmulatorPlatform"], resources: [.copy("Resources")]),
        .testTarget(name: "EmulatorCoreTests", dependencies: ["EmulatorCore", "EmulatorPlatform"]),
        .testTarget(name: "EmulatorNativeTests", dependencies: ["EmulatorNative", "EmulatorCore", "EmulatorPlatform"]),
        .testTarget(name: "MeoMeoPlayerUITests", dependencies: ["OrbitApp"])
    ],
    swiftLanguageModes: [.v5]
)
