import XCTest
import Foundation
import CryptoKit
@testable import EmulatorNative

final class NativeArtifactTests: XCTestCase {
    func testLaunchPlanRejectsExistingSessionWithoutRemovingItsFiles() throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let epoch = UUID()
        let base = fixture.root.appendingPathComponent("runtime", isDirectory: true)
        let plan = try NativeLaunchPlan.make(manifest: fixture.manifest(), artifactRoot: fixture.root,
            cpuCount: 1, memoryMiB: 256, runtimeBaseDirectory: base, epoch: epoch)
        let marker = plan.runtimeDirectory.appendingPathComponent("owned-session.txt")
        try Data("preserve this session".utf8).write(to: marker)
        XCTAssertThrowsError(try NativeLaunchPlan.make(manifest: fixture.manifest(), artifactRoot: fixture.root,
            cpuCount: 1, memoryMiB: 256, runtimeBaseDirectory: base, epoch: epoch))
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "preserve this session")
    }

    func testManifestValidatesHashesAndProducesNativeLaunchPlan() throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }

        let manifest = fixture.manifest()
        let report = try manifest.validate(at: fixture.root)
        XCTAssertEqual(report.kind, .linuxBringup)
        XCTAssertEqual(report.maturity, .probe)
        XCTAssertEqual(report.engine.lastPathComponent, "qemu-system-aarch64")
        XCTAssertTrue(report.evidence.capabilities.contains(.qmpControl))

        let base = fixture.root.appendingPathComponent("runtime", isDirectory: true)
        let plan = try NativeLaunchPlan.make(
            manifest: manifest,
            artifactRoot: fixture.root,
            cpuCount: 1,
            memoryMiB: 256,
            runtimeBaseDirectory: base
        )
        defer { try? FileManager.default.removeItem(at: plan.runtimeDirectory) }

        XCTAssertEqual(plan.artifact.kind, .linuxBringup)
        XCTAssertTrue(plan.arguments.contains("-machine"))
        XCTAssertTrue(plan.arguments.contains("virt,gic-version=3"))
        XCTAssertTrue(plan.arguments.contains("-accel"))
        XCTAssertTrue(plan.arguments.contains("hvf"))
        XCTAssertTrue(plan.arguments.contains("-cpu"))
        XCTAssertTrue(plan.arguments.contains("host"))
        XCTAssertFalse(plan.arguments.contains("-avd"))
        XCTAssertTrue(plan.arguments.contains(where: { $0.contains("readonly=on") }))
        XCTAssertFalse(plan.arguments.contains("-S"))
        XCTAssertLessThan(plan.qmpSocket.path.utf8.count, NativeLaunchPlan.unixSocketMaximumBytes)
        XCTAssertEqual(plan.approvedPhysicalMemory.first?.startAddress, 0x4000_0000)
        XCTAssertEqual(plan.approvedPhysicalMemory.first?.length, UInt64(256 * 1024 * 1024))
        let runtimeAttributes = try FileManager.default.attributesOfItem(atPath: plan.runtimeDirectory.path)
        XCTAssertEqual(
            (runtimeAttributes[.posixPermissions] as? NSNumber)?.uint16Value,
            0o700
        )

        let pausedPlan = try NativeLaunchPlan.make(
            manifest: manifest,
            artifactRoot: fixture.root,
            cpuCount: 1,
            memoryMiB: 256,
            runtimeBaseDirectory: base,
            startPaused: true
        )
        defer { try? FileManager.default.removeItem(at: pausedPlan.runtimeDirectory) }
        XCTAssertTrue(pausedPlan.startPaused)
        XCTAssertTrue(pausedPlan.arguments.contains("-S"))
    }

    func testManifestRejectsHashMismatchAndTraversal() throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }

        var manifest = fixture.manifest()
        let badEngine = NativeArtifactFile(
            relativePath: "qemu-system-aarch64",
            sha256: String(repeating: "0", count: 64),
            executable: true
        )
        manifest = NativeArtifactManifest(
            kind: manifest.kind,
            maturity: manifest.maturity,
            engine: badEngine,
            kernel: manifest.kernel,
            initrd: manifest.initrd,
            disks: manifest.disks,
            engineProvenance: manifest.engineProvenance,
            evidence: manifest.evidence
        )
        XCTAssertThrowsError(try manifest.validate(at: fixture.root)) { error in
            guard case NativeArtifactError.hashMismatch = error else {
                return XCTFail("Expected hash mismatch, got \(error)")
            }
        }

        let traversal = NativeArtifactFile(
            relativePath: "../outside",
            sha256: String(repeating: "0", count: 64),
            executable: true
        )
        manifest = NativeArtifactManifest(
            kind: .linuxBringup,
            maturity: .probe,
            engine: traversal,
            kernel: fixture.manifest().kernel,
            engineProvenance: fixture.manifest().engineProvenance
        )
        XCTAssertThrowsError(try manifest.validate(at: fixture.root)) { error in
            guard case NativeArtifactError.invalidRelativePath = error else {
                return XCTFail("Expected path validation, got \(error)")
            }
        }
    }

    func testManifestRejectsSymlinkEscapeAndSDKEmulatorNames() throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }

        let outside = fixture.root.deletingLastPathComponent().appendingPathComponent("native-outside-\(UUID().uuidString)")
        try Data("outside".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let link = fixture.root.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        let escaped = NativeArtifactManifest(
            kind: .linuxBringup,
            maturity: .probe,
            engine: NativeArtifactFile(relativePath: "escape", sha256: fixture.hash(Data("outside".utf8)), executable: true),
            kernel: fixture.manifest().kernel,
            engineProvenance: fixture.manifest().engineProvenance
        )
        XCTAssertThrowsError(try escaped.validate(at: fixture.root)) { error in
            guard case NativeArtifactError.symlinkEscapesRoot = error else {
                return XCTFail("Expected symlink escape, got \(error)")
            }
        }

        let sdkEngine = fixture.root.appendingPathComponent("emulator")
        try Data("sdk emulator".utf8).write(to: sdkEngine)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sdkEngine.path)
        let sdkManifest = NativeArtifactManifest(
            kind: .linuxBringup,
            maturity: .probe,
            engine: NativeArtifactFile(relativePath: "emulator", sha256: fixture.hash(Data("sdk emulator".utf8)), executable: true),
            kernel: fixture.manifest().kernel,
            engineProvenance: fixture.manifest().engineProvenance
        )
        XCTAssertThrowsError(try sdkManifest.validate(at: fixture.root)) { error in
            guard case NativeArtifactError.sdkEmulatorNotAllowed = error else {
                return XCTFail("Expected SDK emulator rejection, got \(error)")
            }
        }
    }

    func testLaunchPlanCleansPrivateRuntimeWhenSocketPathIsTooLong() throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let longBase = fixture.root.appendingPathComponent(String(repeating: "runtime-segment-", count: 8), isDirectory: true)
        let epoch = UUID()
        let sessionName = "mmp-" + String(epoch.uuidString.replacingOccurrences(of: "-", with: "").prefix(12))
        let expectedRuntime = longBase.appendingPathComponent(sessionName, isDirectory: true)

        XCTAssertThrowsError(try NativeLaunchPlan.make(
            manifest: fixture.manifest(),
            artifactRoot: fixture.root,
            cpuCount: 1,
            memoryMiB: 256,
            runtimeBaseDirectory: longBase,
            epoch: epoch
        )) { error in
            guard case NativeLaunchError.socketPathTooLong = error else {
                return XCTFail("Expected short-socket validation, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: expectedRuntime.path))
        try? FileManager.default.removeItem(at: longBase)
    }
}

private final class ArtifactFixture {
    let root: URL
    private let files: [String: Data]

    init() throws {
        let rootURL = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("mmp-artifacts-\(UUID().uuidString)", isDirectory: true)
        let fileData: [String: Data] = [
            "qemu-system-aarch64": Data("native qemu probe".utf8),
            "Image": Data("linux kernel probe".utf8),
            "initrd.img": Data("initrd probe".utf8),
            "userdata.raw": Data(repeating: 0x2A, count: 4096)
        ]
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        for (name, data) in fileData {
            let url = rootURL.appendingPathComponent(name)
            try data.write(to: url)
            if name == "qemu-system-aarch64" {
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
        }
        root = rootURL
        files = fileData
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func manifest() -> NativeArtifactManifest {
        func artifact(_ path: String, executable: Bool = false) -> NativeArtifactFile {
            NativeArtifactFile(
                relativePath: path,
                sha256: hash(files[path]!),
                sizeBytes: UInt64(files[path]!.count),
                executable: executable
            )
        }
        return NativeArtifactManifest(
            kind: .linuxBringup,
            maturity: .probe,
            engine: artifact("qemu-system-aarch64", executable: true),
            kernel: artifact("Image"),
            initrd: artifact("initrd.img"),
            disks: [NativeArtifactDisk(role: "userdata", format: .raw, artifact: artifact("userdata.raw"))],
            engineProvenance: NativeEngineProvenance(
                sourceURL: "https://gitlab.com/qemu-project/qemu",
                revision: "probe-revision",
                build: NativeBuildProvenance(builder: "local", toolchain: "Apple clang", buildID: "probe-build")
            ),
            evidence: NativeArtifactEvidence(capabilities: [.qmpControl, .serialConsole, .physicalMemoryRead])
        )
    }
}
