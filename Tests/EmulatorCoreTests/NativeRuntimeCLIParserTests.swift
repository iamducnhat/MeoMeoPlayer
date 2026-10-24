import Foundation
import XCTest

/// These tests exercise the built command-line boundary instead of copying
/// its parser into a test helper.  They intentionally stop before package
/// verification, so they never install a system or touch a device store.
final class NativeRuntimeCLIParserTests: XCTestCase {
    func testSystemInstallRejectsMissingDataDirectoryValue() throws {
        let result = try runRuntime([
            "system-install", "/tmp/meomeo-parser-missing.meomeosystem",
            "--data-directory"
        ])

        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.stderr.contains("--data-directory requires"), result.stderr)
    }

    func testSystemInstallRejectsRelativeDataDirectory() throws {
        let result = try runRuntime([
            "system-install", "/tmp/meomeo-parser-relative.meomeosystem",
            "--data-directory", "relative-store"
        ])

        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.stderr.contains("absolute local filesystem paths"), result.stderr)
    }

    func testSystemInstallRejectsRelativePromotionReceipt() throws {
        let result = try runRuntime([
            "system-install", "/tmp/meomeo-parser-relative-receipt.meomeosystem",
            "--promotion-receipt", "receipt.json"
        ])

        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.stderr.contains("absolute local filesystem paths"), result.stderr)
    }

    func testSystemInstallRejectsDuplicateAndUnknownOptions() throws {
        let duplicate = try runRuntime([
            "system-install", "/tmp/meomeo-parser-duplicate.meomeosystem",
            "--data-directory", "/tmp/meomeo-one",
            "--data-directory", "/tmp/meomeo-two"
        ])
        XCTAssertNotEqual(duplicate.status, 0)
        XCTAssertTrue(duplicate.stderr.contains("may appear only once"), duplicate.stderr)

        let unknown = try runRuntime([
            "system-install", "/tmp/meomeo-parser-unknown.meomeosystem",
            "--unsupported", "/tmp/meomeo-value"
        ])
        XCTAssertNotEqual(unknown.status, 0)
        XCTAssertTrue(unknown.stderr.contains("does not recognize option --unsupported"), unknown.stderr)
    }

    func testSystemInstallAcceptsBothExplicitOptionsInEitherOrderBeforePackageValidation() throws {
        let root = try makeValidStoreRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let optionOrders = [
            ["--data-directory", root.path, "--promotion-receipt", "/tmp/meomeo-parser-receipt.json"],
            ["--promotion-receipt", "/tmp/meomeo-parser-receipt.json", "--data-directory", root.path]
        ]
        for options in optionOrders {
            let result = try runRuntime([
                "system-install", "/tmp/meomeo-parser-missing-package.meomeosystem"
            ] + options)

            // The parser accepted both options and the command reached
            // package validation.  It must fail before any destination is
            // created.
            XCTAssertNotEqual(result.status, 0)
            XCTAssertFalse(result.stderr.contains("does not recognize option"), result.stderr)
            XCTAssertFalse(result.stderr.contains("may appear only once"), result.stderr)
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("Systems/MeoMeoAndroid.meomeosystem").path
            )
        )
    }

    func testSystemInstallRejectsSymlinkedDataDirectoryBeforeLifecycleChecks() throws {
        let realRoot = try makeValidStoreRoot()
        defer { try? FileManager.default.removeItem(at: realRoot) }

        let linkParent = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeo-cli-link-parent-(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: linkParent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: linkParent) }
        let redirectedRoot = linkParent.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: redirectedRoot, withDestinationURL: realRoot)

        let package = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeo-cli-empty-(UUID().uuidString).meomeosystem", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: package) }

        let result = try runRuntime([
            "system-install", package.path,
            "--data-directory", redirectedRoot.path
        ])
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.stderr.contains("must not be redirected by a symbolic link"), result.stderr)
    }

    private struct RuntimeResult {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private func runRuntime(_ arguments: [String]) throws -> RuntimeResult {
        let executable = try runtimeExecutable()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        let stdoutData = stdout.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return RuntimeResult(
            status: process.terminationStatus,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self)
        )
    }

    private func runtimeExecutable() throws -> URL {
        let candidates = [
            ProcessInfo.processInfo.environment["MEOMEO_RUNTIME_BINARY"].map(URL.init(fileURLWithPath:)),
            URL(fileURLWithPath: CommandLine.arguments[0])
                .deletingLastPathComponent()
                .appendingPathComponent("MeoMeoRuntime"),
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent(".build/arm64-apple-macosx/debug/MeoMeoRuntime"),
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent(".build/debug/MeoMeoRuntime")
        ].compactMap { $0 }

        if let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) {
            return executable
        }
        throw XCTSkip("MeoMeoRuntime is not built; set MEOMEO_RUNTIME_BINARY to run CLI parser tests.")
    }

    private func makeValidStoreRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meomeo-cli-store-(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("[]".utf8).write(
            to: root.appendingPathComponent("devices.json"),
            options: [.withoutOverwriting]
        )
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Runtime", isDirectory: true),
            withIntermediateDirectories: false
        )
        return root
    }
}
