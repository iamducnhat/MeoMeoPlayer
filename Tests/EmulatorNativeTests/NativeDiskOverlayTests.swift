import XCTest
import Foundation
import CryptoKit
@testable import EmulatorNative

final class NativeDiskOverlayTests: XCTestCase {
    func testCreatesPrivateOverlayFromVerifiedBackingDiskAndPreservesBase() throws {
        let fixture = try OverlayFixture()
        defer { fixture.remove() }

        let validation = try fixture.manifest().validate(at: fixture.root)
        guard let base = validation.disks.first else {
            return XCTFail("Fixture must contain a verified backing disk")
        }
        let runtime = fixture.root.appendingPathComponent("runtime", isDirectory: true)
        let overlay = try NativeDiskOverlay.create(
            from: base,
            validation: validation,
            runtimeDirectory: runtime,
            overlayName: "userdata",
            // The success case checks disk isolation, not process startup
            // speed on a host concurrently compiling the Android engine.
            timeout: 20
        )

        XCTAssertEqual(overlay.role, "userdata")
        XCTAssertEqual(overlay.baseFormat, .raw)
        XCTAssertEqual(overlay.baseSHA256, fixture.hash(fixture.baseData))
        XCTAssertTrue(FileManager.default.fileExists(atPath: overlay.overlayURL.path))
        XCTAssertEqual(try fixture.permissions(of: runtime), 0o700)
        XCTAssertEqual(try fixture.permissions(of: overlay.overlayURL), 0o600)
        XCTAssertEqual(try Data(contentsOf: fixture.baseURL), fixture.baseData)

        let invocation = try String(contentsOf: fixture.invocationURL, encoding: .utf8)
        XCTAssertTrue(invocation.contains("create"))
        XCTAssertTrue(invocation.contains("-f\nqcow2"))
        XCTAssertTrue(invocation.contains("-F\nraw"))
        XCTAssertTrue(invocation.contains("-b\n\(fixture.baseURL.path)"))
        let runtimeNames = try FileManager.default.contentsOfDirectory(atPath: runtime.path)
        XCTAssertEqual(runtimeNames, ["userdata.qcow2"])
    }

    func testExistingOverlayIsNeverOverwritten() throws {
        let fixture = try OverlayFixture()
        defer { fixture.remove() }
        let validation = try fixture.manifest().validate(at: fixture.root)
        guard let base = validation.disks.first else {
            return XCTFail("Fixture must contain a verified backing disk")
        }
        let runtime = fixture.root.appendingPathComponent("runtime", isDirectory: true)
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtime.path)
        let existing = runtime.appendingPathComponent("userdata.qcow2")
        let original = Data("existing overlay".utf8)
        try original.write(to: existing)

        XCTAssertThrowsError(try NativeDiskOverlay.create(
            from: base,
            validation: validation,
            runtimeDirectory: runtime,
            overlayName: "userdata",
            timeout: 2
        )) { error in
            guard case NativeDiskOverlayError.overlayAlreadyExists(let url) = error else {
                return XCTFail("Expected create-only overlay rejection, got \(error)")
            }
            XCTAssertEqual(url.path, existing.path)
        }
        XCTAssertEqual(try Data(contentsOf: existing), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.invocationURL.path))
    }

    func testExistingRuntimeModeIsNeverChanged() throws {
        let fixture = try OverlayFixture()
        defer { fixture.remove() }
        let validation = try fixture.manifest().validate(at: fixture.root)
        guard let base = validation.disks.first else {
            return XCTFail("Fixture must contain a verified backing disk")
        }
        let runtime = fixture.root.appendingPathComponent("runtime", isDirectory: true)
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runtime.path)

        XCTAssertThrowsError(try NativeDiskOverlay.create(
            from: base,
            validation: validation,
            runtimeDirectory: runtime,
            overlayName: "userdata",
            timeout: 2
        )) { error in
            guard case NativeDiskOverlayError.runtimeDirectoryNotPrivate(let url, let permissions) = error else {
                return XCTFail("Expected existing runtime permission rejection, got \(error)")
            }
            XCTAssertEqual(url.path, runtime.path)
            XCTAssertEqual(permissions, 0o755)
        }
        XCTAssertEqual(try fixture.permissions(of: runtime), 0o755)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.invocationURL.path))
    }

    func testRuntimeSymlinkIsRejectedWithoutFollowingIt() throws {
        let fixture = try OverlayFixture()
        defer { fixture.remove() }
        let validation = try fixture.manifest().validate(at: fixture.root)
        guard let base = validation.disks.first else {
            return XCTFail("Fixture must contain a verified backing disk")
        }
        let target = fixture.root.appendingPathComponent("target", isDirectory: true)
        let runtime = fixture.root.appendingPathComponent("runtime", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: runtime, withDestinationURL: target)

        XCTAssertThrowsError(try NativeDiskOverlay.create(
            from: base,
            validation: validation,
            runtimeDirectory: runtime,
            overlayName: "userdata",
            timeout: 2
        )) { error in
            guard case NativeDiskOverlayError.invalidRuntimeDirectory(let url) = error else {
                return XCTFail("Expected symlink runtime rejection, got \(error)")
            }
            XCTAssertEqual(url.path, runtime.path)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("userdata.qcow2").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.invocationURL.path))
    }

    func testTimeoutRemovesTemporaryOverlayAndPrivateRuntime() throws {
        let fixture = try OverlayFixture(mode: .hang)
        defer { fixture.remove() }
        let validation = try fixture.manifest().validate(at: fixture.root)
        guard let base = validation.disks.first else {
            return XCTFail("Fixture must contain a verified backing disk")
        }
        let runtime = fixture.root.appendingPathComponent("runtime", isDirectory: true)

        XCTAssertThrowsError(try NativeDiskOverlay.create(
            from: base,
            validation: validation,
            runtimeDirectory: runtime,
            overlayName: "userdata",
            timeout: 0.05
        )) { error in
            guard case NativeDiskOverlayError.processTimedOut = error else {
                return XCTFail("Expected qemu-img timeout, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: runtime.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.invocationURL.path))
    }

    func testNonzeroDiskToolFailureCleansTemporaryFiles() throws {
        let fixture = try OverlayFixture(mode: .fail)
        defer { fixture.remove() }
        let validation = try fixture.manifest().validate(at: fixture.root)
        guard let base = validation.disks.first else {
            return XCTFail("Fixture must contain a verified backing disk")
        }
        let runtime = fixture.root.appendingPathComponent("runtime", isDirectory: true)

        XCTAssertThrowsError(try NativeDiskOverlay.create(
            from: base,
            validation: validation,
            runtimeDirectory: runtime,
            overlayName: "userdata",
            timeout: 2
        )) { error in
            guard case NativeDiskOverlayError.processFailed(_, let status, let stderr) = error else {
                return XCTFail("Expected qemu-img failure, got \(error)")
            }
            XCTAssertEqual(status, 7)
            XCTAssertTrue(stderr.contains("fixture failure"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: runtime.appendingPathComponent("userdata.qcow2").path))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: runtime.path)) ?? []
        XCTAssertTrue(names.isEmpty)
    }

    func testOverlayRequiresManifestVerifiedDiskTool() throws {
        let fixture = try OverlayFixture()
        defer { fixture.remove() }
        var manifest = fixture.manifest()
        manifest = NativeArtifactManifest(
            kind: manifest.kind,
            maturity: manifest.maturity,
            engine: manifest.engine,
            disks: manifest.disks,
            engineProvenance: manifest.engineProvenance
        )
        let validation = try manifest.validate(at: fixture.root)
        guard let base = validation.disks.first else {
            return XCTFail("Fixture must contain a verified backing disk")
        }
        XCTAssertThrowsError(try NativeDiskOverlay.create(
            from: base,
            validation: validation,
            runtimeDirectory: fixture.root.appendingPathComponent("runtime", isDirectory: true)
        )) { error in
            guard case NativeDiskOverlayError.diskToolMissing = error else {
                return XCTFail("Expected missing disk-tool rejection, got \(error)")
            }
        }
    }

    func testDiskToolIsRehashedAfterManifestValidation() throws {
        let fixture = try OverlayFixture()
        defer { fixture.remove() }
        let validation = try fixture.manifest().validate(at: fixture.root)
        guard let base = validation.disks.first else {
            return XCTFail("Fixture must contain a verified backing disk")
        }
        try Data("changed after validation".utf8).write(to: fixture.root.appendingPathComponent("qemu-img"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.root.appendingPathComponent("qemu-img").path)

        XCTAssertThrowsError(try NativeDiskOverlay.create(
            from: base,
            validation: validation,
            runtimeDirectory: fixture.root.appendingPathComponent("runtime", isDirectory: true),
            overlayName: "userdata",
            timeout: 2
        )) { error in
            guard case NativeDiskOverlayError.diskToolHashMismatch(let url, _, _) = error else {
                return XCTFail("Expected qemu-img rehash rejection, got \(error)")
            }
            XCTAssertEqual(url.path, fixture.root.appendingPathComponent("qemu-img").path)
        }
    }
}

private final class OverlayFixture {
    enum Mode { case success, hang, fail }

    let root: URL
    let baseURL: URL
    let invocationURL: URL
    let baseData: Data
    private let files: [String: Data]

    init(mode: Mode = .success) throws {
        let fixtureRoot = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("mmp-overlay-\(UUID().uuidString)", isDirectory: true)
        root = fixtureRoot
        baseData = Data((0..<4096).map { UInt8($0 & 0xFF) })
        baseURL = fixtureRoot.appendingPathComponent("userdata.raw", isDirectory: false)
        invocationURL = fixtureRoot.appendingPathComponent("invocation.log", isDirectory: false)
        try FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: true)
        try baseData.write(to: baseURL)

        let engine = Data("#!/bin/sh\nexit 0\n".utf8)
        let toolBody: String
        switch mode {
        case .success:
            toolBody = """
            #!/bin/sh
            set -eu
            printf '%s\\n' "$@" > '\(invocationURL.path)'
            output=''
            for argument in "$@"; do output="$argument"; done
            printf 'fixture qcow2' > "$output"
            """
        case .hang:
            toolBody = """
            #!/bin/sh
            while :; do :; done
            """
        case .fail:
            toolBody = """
            #!/bin/sh
            echo 'fixture failure' >&2
            exit 7
            """
        }
        let tool = Data(toolBody.utf8)
        files = [
            "qemu-system-aarch64": engine,
            "qemu-img": tool,
            "userdata.raw": baseData
        ]
        let engineURL = root.appendingPathComponent("qemu-system-aarch64")
        let toolURL = root.appendingPathComponent("qemu-img")
        try engine.write(to: engineURL)
        try tool.write(to: toolURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engineURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: toolURL.path)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func permissions(of url: URL) throws -> UInt16 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
    }

    func manifest() -> NativeArtifactManifest {
        func artifact(_ name: String, executable: Bool = false) -> NativeArtifactFile {
            NativeArtifactFile(
                relativePath: name,
                sha256: hash(files[name]!),
                sizeBytes: UInt64(files[name]!.count),
                executable: executable
            )
        }
        return NativeArtifactManifest(
            kind: .linuxBringup,
            maturity: .probe,
            engine: artifact("qemu-system-aarch64", executable: true),
            disks: [NativeArtifactDisk(role: "userdata", format: .raw, artifact: artifact("userdata.raw"))],
            engineProvenance: NativeEngineProvenance(
                sourceURL: "https://gitlab.com/qemu-project/qemu",
                revision: "overlay-fixture",
                build: NativeBuildProvenance(builder: "fixture", toolchain: "fixture", buildID: "overlay-fixture")
            ),
            diskTool: artifact("qemu-img", executable: true)
        )
    }
}
