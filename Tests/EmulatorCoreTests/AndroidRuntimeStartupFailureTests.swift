import Foundation
import EmulatorCore
@testable import EmulatorPlatform
import XCTest

final class AndroidRuntimeStartupFailureTests: XCTestCase {
    func testUserdataSpaceFatalProducesShortMessageWithoutRawHeader() {
        let output = """
        INFO | Checking: hasSufficientDiskSpace
        INFO |   Ok: Disk space requirements to run avd are met
        FATAL | Not enough space to create userdata partition. Available: 5466.54 MB at /tmp/device.avd, need 7372.80 MB.
        """

        let message = AndroidRuntimeStoragePolicy.startupFailureMessage(from: output)

        XCTAssertEqual(
            message,
            "Not enough disk space to start Android: 5466.54 MB is available and 7372.80 MB is needed for userdata. Free at least 1906.26 MB, then try again. Your Android data is intact. Open Runtime Log for details."
        )
        XCTAssertFalse(message?.contains("FATAL") == true)
        XCTAssertFalse(message?.contains("/tmp/device.avd") == true)
    }

    func testUserdataSpaceParserIgnoresUnrelatedOutput() {
        XCTAssertNil(
            AndroidRuntimeStoragePolicy.startupFailureMessage(
                from: "ERROR | renderer telemetry is unavailable\nINFO | graphics adapter ready\n"
            )
        )
    }

    func testRendererFatalMarkerProducesPlainActionableMessageAndKeepsRawContext() {
        let output = ProcessResult(
            stdout: Data(
                """
                ERROR | Could not load gfxstream backend library: dlopen failed with symbol __ZTV11SamplerData
                ERROR | Could not initialize Opengl ES Emulation! (Error: -1)
                ERROR | Could not start renderer
                """.utf8
            ),
            status: -1
        )
        var cursor = AndroidRuntimeStartupLogCursor()

        let evidence = cursor.scan(output)

        XCTAssertEqual(evidence?.kind, .openglInitialization)
        XCTAssertTrue(evidence?.rawText.contains("__ZTV11SamplerData") == true)
        XCTAssertTrue(evidence?.rawText.contains("Could not start renderer") == true)
        XCTAssertEqual(
            evidence?.userMessage,
            "Android couldn’t start the graphics renderer. Open Runtime Log for details, then try again."
        )
        XCTAssertFalse(evidence?.userMessage.contains("software rendering") == true)
        XCTAssertFalse(evidence?.userMessage.contains("libgfxstream") == true)
    }

    func testLibraryLoadFailureAloneDoesNotStopARecoverableRetry() {
        let output = ProcessResult(
            stdout: Data(
                """
                ERROR | Could not load gfxstream backend library: dlopen failed with symbol __ZTV11SamplerData
                INFO | SharedLibrary::open for fallback renderer library succeeded
                INFO | Graphics Adapter Android Emulator OpenGL ES Translator
                """.utf8
            ),
            status: -1
        )
        var cursor = AndroidRuntimeStartupLogCursor()

        XCTAssertNil(cursor.scan(output))
    }

    func testOpenGLInitializationMarkerIsDetectedWithoutLibraryContext() {
        let output = ProcessResult(
            stdout: Data("ERROR | Could not initialize Opengl ES Emulation! (Error: -1)\n".utf8),
            status: -1
        )
        var cursor = AndroidRuntimeStartupLogCursor()

        XCTAssertEqual(cursor.scan(output)?.kind, .openglInitialization)
    }

    func testBenignRendererOutputDoesNotCreateStartupFailure() {
        let output = ProcessResult(
            stdout: Data(
                """
                ERROR | renderer telemetry is unavailable for this optional probe
                INFO | Graphics Adapter Android Emulator OpenGL ES Translator
                INFO | Graphics API Version OpenGL ES 3.0
                """.utf8
            ),
            status: -1
        )
        var cursor = AndroidRuntimeStartupLogCursor()

        XCTAssertNil(cursor.scan(output))
    }

    func testCursorDoesNotRediscoverFatalLineBeforeCurrentOffset() {
        let initial = Data("ERROR | Could not start renderer\n".utf8)
        var cursor = AndroidRuntimeStartupLogCursor()

        XCTAssertNotNil(cursor.scan(ProcessResult(stdout: initial, status: -1)))
        XCTAssertEqual(cursor.stdoutOffset, initial.count)

        let appended = Data((String(decoding: initial, as: UTF8.self) + "INFO | still draining output\n").utf8)
        XCTAssertNil(cursor.scan(ProcessResult(stdout: appended, status: -1)))
        XCTAssertEqual(cursor.stdoutOffset, appended.count)
    }

    func testCursorMatchesMarkerSplitAcrossSnapshots() {
        var cursor = AndroidRuntimeStartupLogCursor()

        XCTAssertNil(
            cursor.scan(
                ProcessResult(
                    stderr: Data("ERROR | Could not start ".utf8),
                    status: -1
                )
            )
        )
        let second = Data("ERROR | Could not start renderer\n".utf8)
        XCTAssertNotNil(
            cursor.scan(
                ProcessResult(
                    stderr: second,
                    status: -1
                )
            )
        )
    }

    func testStreamsHaveIndependentOffsets() {
        let stdout = Data("INFO | Graphics Adapter\n".utf8)
        let stderr = Data("ERROR | unrelated warning\n".utf8)
        var cursor = AndroidRuntimeStartupLogCursor()

        XCTAssertNil(cursor.scan(ProcessResult(stdout: stdout, stderr: stderr, status: -1)))
        XCTAssertEqual(cursor.stdoutOffset, stdout.count)
        XCTAssertEqual(cursor.stderrOffset, stderr.count)

        let nextStderr = Data((String(decoding: stderr, as: UTF8.self) + "ERROR | Could not initialize Opengl ES Emulation! (Error: -1)\n").utf8)
        let evidence = cursor.scan(ProcessResult(stdout: stdout, stderr: nextStderr, status: -1))
        XCTAssertEqual(evidence?.kind, .openglInitialization)
        XCTAssertEqual(cursor.stdoutOffset, stdout.count)
        XCTAssertEqual(cursor.stderrOffset, nextStderr.count)
    }

    func testLargeIncrementKeepsOffsetBoundedAndScansRetainedSuffix() {
        var cursor = AndroidRuntimeStartupLogCursor()
        var output = Data(repeating: 0x78, count: 300 * 1024)
        output.append(contentsOf: Data("\nERROR | Could not start renderer\n".utf8))

        let evidence = cursor.scan(ProcessResult(stdout: output, status: -1))

        XCTAssertEqual(evidence?.kind, .rendererStart)
        XCTAssertEqual(cursor.stdoutOffset, output.count)
    }
}
