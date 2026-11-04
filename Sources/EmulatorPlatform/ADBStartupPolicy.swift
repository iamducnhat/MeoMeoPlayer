import Foundation
import EmulatorCore

/// Separates executable loading from the private server's acknowledgement deadline.
enum ADBStartupPolicy {
    static func validateExecutable(adb: URL, environment: [String: String]) async throws {
        let result = try await ProcessRunner.run(
            executable: adb,
            arguments: ["version"],
            environment: environment,
            timeout: 30,
            outputLimit: 16_384
        )
        guard result.status == 0,
              !result.stdoutTruncated, !result.stderrTruncated,
              result.stdoutText.hasPrefix("Android Debug Bridge version ") else {
            throw OrbitError.message("The selected ADB executable did not return a valid version. Reinstall the Android system package.")
        }
    }
}
