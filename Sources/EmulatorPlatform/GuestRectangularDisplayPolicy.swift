import EmulatorCore
import Foundation

/// Removes only emulator hardware-skin overlays from a managed rectangular
/// guest. Android keeps mutable overlay state in userdata, so changing the
/// host skin selector alone does not migrate an existing instance.
public struct GuestRectangularDisplayPolicy: Sendable {
    public init() {}

    public func apply(to client: ADBClient, instanceID: UUID) async throws -> Int {
        let fence = await client.managedRootReadinessFenceSnapshot()
        guard let session = fence.fence, session.instanceID == instanceID else {
            throw OrbitError.message("The Android session changed before display setup.")
        }
        try await client.verifyManagedRootReadinessFence(fence)
        let userText = try await client.shell(["am", "get-current-user"], maxOutputBytes: 4_096)
        guard let currentUser = Int(userText.trimmingCharacters(in: .whitespacesAndNewlines)),
              currentUser >= 0 else {
            throw OrbitError.message("Android did not report its current user for display setup.")
        }
        var changes = 0
        for user in Set([0, currentUser]).sorted() {
            try await client.verifyManagedRootReadinessFence(fence)
            let list = try await client.shell(["cmd", "overlay", "list", "--user", String(user)], maxOutputBytes: 256 * 1_024)
            try Self.validateOverlayList(list)
            let packages = Self.enabledDeviceSkinOverlays(in: list)
            for package in packages {
                try await client.verifyManagedRootReadinessFence(fence)
                _ = try await client.shell([
                    "cmd", "overlay", "disable", "--user", String(user), package
                ], maxOutputBytes: 64 * 1_024)
                changes += 1
            }
            if !packages.isEmpty {
                try await client.verifyManagedRootReadinessFence(fence)
                let verified = try await client.shell([
                    "cmd", "overlay", "list", "--user", String(user)
                ], maxOutputBytes: 256 * 1_024)
                try Self.validateOverlayList(verified)
                guard Self.enabledDeviceSkinOverlays(in: verified).isEmpty else {
                    throw OrbitError.message("Android could not remove the old device-skin overlay. Restart the device and try again.")
                }
            }
        }
        try await client.verifyManagedRootReadinessFence(fence)
        return changes
    }

    static func enabledDeviceSkinOverlays(in output: String) -> [String] {
        let prefixes = ["com.android.internal.emulation.pixel_", "com.android.systemui.emulation.pixel_"]
        return Set(output.split(whereSeparator: \.isNewline).compactMap { raw -> String? in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("[x] ") else { return nil }
            let package = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            guard let prefix = prefixes.first(where: { package.hasPrefix($0) }) else { return nil }
            let suffix = package.dropFirst(prefix.count)
            guard !suffix.isEmpty, suffix.allSatisfy({
                $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_")
            }) else { return nil }
            return package
        }).sorted()
    }

    private static func validateOverlayList(_ output: String) throws {
        guard output.split(whereSeparator: \.isNewline).contains(where: {
            $0.trimmingCharacters(in: .whitespaces) == "android"
        }) else {
            throw OrbitError.message("Android's overlay list was unavailable during display setup.")
        }
    }
}
