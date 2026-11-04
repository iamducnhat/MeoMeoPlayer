import EmulatorCore
import Foundation

/// Keeps the managed rectangular guest on the physical-navigation contract.
///
/// The macOS player sends Back, Home, and Recent as host key events. The guest
/// must therefore use Android's three-button *interaction mode* while keeping
/// the software navigation surface hidden. This is deliberately a small
/// migration policy: it verifies the effective resources and property first,
/// and only selects the known AOSP three-button RRO when an older userdata
/// image still has a non-zero mode.
///
/// AOSP source contracts:
/// - `config_navBarInteractionMode` defines 0 as three-button mode:
///   https://android.googlesource.com/platform/frameworks/base/+/android-16.0.0_r4/core/res/res/values/config.xml
/// - The three-button overlay's package and category are declared here:
///   https://android.googlesource.com/platform/frameworks/base/+/android-16.0.0_r4/packages/overlays/NavigationBarMode3ButtonOverlay/AndroidManifest.xml
/// - `cmd overlay enable-exclusive --category` is implemented here:
///   https://android.googlesource.com/platform/frameworks/base/+/android-16.0.0_r4/services/core/java/com/android/server/om/OverlayManagerShellCommand.java
public struct GuestPhysicalNavigationPolicy: Sendable {
    static let threeButtonOverlayPackage = "com.android.internal.systemui.navbar.threebutton"
    /// The AOSP gestural RRO is a separate overlay from the effective resource
    /// lookup. An enabled stale package is conflicting mutable navigation state
    /// even when the product resource currently resolves to mode 0.
    static let gesturalOverlayPackage = "com.android.internal.systemui.navbar.gestural"
    static let navigationModeResource = "android:integer/config_navBarInteractionMode"
    static let showNavigationBarResource = "android:bool/config_showNavigationBar"

    public struct Result: Equatable, Sendable {
        public let usersChecked: [Int]
        public let usersChanged: [Int]

        public init(usersChecked: [Int], usersChanged: [Int]) {
            self.usersChecked = usersChecked
            self.usersChanged = usersChanged
        }
    }

    public init() {}

    /// Verifies physical navigation with the temporary ADB authority required
    /// by the managed guest's protected `qemu.hw.mainkeys` property.
    ///
    /// The existing `apply(to:instanceID:)` operation remains the policy's
    /// unprivileged, fence-aware implementation. This wrapper owns only the
    /// short-lived ADB identity transition around it. A caller that already
    /// owns a root ADB session may pass `restoringADBIdentity: false` to keep
    /// that authority for the remainder of its boot handshake.
    public func applyWithSystemAccess(
        to client: ADBClient,
        instanceID: UUID,
        restoringADBIdentity: Bool = true
    ) async throws -> Result {
        let fence = await client.managedRootReadinessFenceSnapshot()
        guard let session = fence.fence, session.instanceID == instanceID else {
            throw OrbitError.message("The Android session changed before physical navigation setup.")
        }
        try await client.verifyManagedRootReadinessFence(fence)

        var temporaryRootMayBeActive = false
        var temporaryRootWasConfirmed = false

        do {
            let initialADB = try await client.rootStatus()
            try await client.verifyManagedRootReadinessFence(fence)

            let initiallyRoot = initialADB.uid == 0 && initialADB.isRoot
            if !initiallyRoot {
                // Set this before issuing `adb root`: if the transport drops
                // after the request, failure cleanup must still probe the
                // exact fenced guest before deciding whether to unroot it.
                temporaryRootMayBeActive = true
                let elevatedADB = try await client.root()
                try await client.verifyManagedRootReadinessFence(fence)
                guard elevatedADB.uid == 0, elevatedADB.isRoot else {
                    throw OrbitError.message("ADB did not report UID 0 after requesting temporary root access.")
                }
                temporaryRootWasConfirmed = true
            }

            try await client.verifyManagedRootReadinessFence(fence)
            let result = try await apply(to: client, instanceID: instanceID)
            try await client.verifyManagedRootReadinessFence(fence)

            if restoringADBIdentity, temporaryRootWasConfirmed {
                try await client.verifyManagedRootReadinessFence(fence)
                let restoredADB = try await client.unroot()
                try await client.verifyManagedRootReadinessFence(fence)
                guard let uid = restoredADB.uid,
                      uid != 0,
                      !restoredADB.isRoot else {
                    throw OrbitError.message("ADB did not restore its initial non-root identity after physical navigation setup.")
                }
                temporaryRootMayBeActive = false
                temporaryRootWasConfirmed = false
            }

            return result
        } catch {
            if temporaryRootMayBeActive {
                await Self.restoreTemporaryADBIdentityIfSafe(client: client, fence: fence)
            }
            throw error
        }
    }

    /// Failure cleanup is deliberately unstructured so cancellation of the
    /// navigation operation cannot strand a temporary root session. Every
    /// guest-changing step is fenced immediately before it; a replacement
    /// session therefore causes cleanup to stop without issuing `unroot`.
    private static func restoreTemporaryADBIdentityIfSafe(
        client: ADBClient,
        fence: ADBSessionFenceSnapshot
    ) async {
        let cleanupTask = Task.detached(priority: .utility) {
            guard (try? await client.verifyManagedRootReadinessFence(fence)) != nil else {
                return
            }
            guard let currentADB = try? await client.rootStatus(),
                  currentADB.uid == 0,
                  currentADB.isRoot else {
                return
            }
            guard (try? await client.verifyManagedRootReadinessFence(fence)) != nil else {
                return
            }

            guard let restoredADB = try? await client.unroot(),
                  let uid = restoredADB.uid,
                  uid != 0,
                  !restoredADB.isRoot else {
                return
            }
            // Keep the cleanup receipt fenced as well. A changed session is
            // surfaced to the caller through its original operation error,
            // while this final check prevents claiming cleanup for a guest we
            // no longer own.
            _ = try? await client.verifyManagedRootReadinessFence(fence)
        }
        await cleanupTask.value
    }

    /// Verifies and, when needed, migrates the effective navigation RRO for
    /// user 0 and the current Android user. A missing three-button overlay is
    /// a blocking product-image error; silently guessing another package
    /// would leave edge gestures intercepting touches again.
    public func apply(to client: ADBClient, instanceID: UUID) async throws -> Result {
        let fence = await client.managedRootReadinessFenceSnapshot()
        guard let session = fence.fence, session.instanceID == instanceID else {
            throw OrbitError.message("The Android session changed before physical navigation setup.")
        }
        try await client.verifyManagedRootReadinessFence(fence)

        let userText = try await client.shell(["am", "get-current-user"], maxOutputBytes: 4 * 1_024)
        guard let currentUser = Int(userText.trimmingCharacters(in: .whitespacesAndNewlines)),
              currentUser >= 0 else {
            throw OrbitError.message("Android did not report its current user for physical navigation setup.")
        }

        var usersChecked: [Int] = []
        var usersChanged: [Int] = []
        for user in Set([0, currentUser]).sorted() {
            try await client.verifyManagedRootReadinessFence(fence)
            let overlayList = try await client.shell([
                "cmd", "overlay", "list", "--user", String(user)
            ], maxOutputBytes: 256 * 1_024)
            try Self.validateOverlayList(overlayList)

            let modeOutput = try await client.shell([
                "cmd", "overlay", "lookup", "--user", String(user),
                "android", Self.navigationModeResource
            ], maxOutputBytes: 4 * 1_024)
            guard let mode = Self.navigationMode(from: modeOutput) else {
                throw OrbitError.message("Android returned an invalid navigation mode for user \(user).")
            }

            let showNavigationBarOutput = try await client.shell([
                "cmd", "overlay", "lookup", "--user", String(user),
                "android", Self.showNavigationBarResource
            ], maxOutputBytes: 4 * 1_024)
            guard Self.booleanResourceValue(from: showNavigationBarOutput) == false else {
                throw OrbitError.message("Android's software navigation surface is enabled for user \(user); physical host navigation cannot be used safely.")
            }

            guard try await client.getProperty("qemu.hw.mainkeys") == "1" else {
                throw OrbitError.message("Android did not advertise qemu.hw.mainkeys=1; physical host navigation is unavailable.")
            }

            let hasThreeButtonOverlay = Self.hasAvailableOverlay(
                named: Self.threeButtonOverlayPackage,
                in: overlayList
            )
            let threeButtonEnabled = Self.isEnabledOverlay(
                named: Self.threeButtonOverlayPackage,
                in: overlayList
            )
            let gesturalEnabled = Self.isEnabledOverlay(
                named: Self.gesturalOverlayPackage,
                in: overlayList
            )

            // Do not trust the scalar resource alone. An old userdata image
            // can retain an enabled gestural RRO alongside a mode-0 lookup.
            // Select the exact AOSP three-button RRO whenever related gesture
            // overlay state is active or the known package is available but
            // not selected. A clean mode-0 base configuration remains valid
            // when no related gesture overlay is active.
            let needsThreeButtonSelection = mode != 0
                || gesturalEnabled
                || (hasThreeButtonOverlay && !threeButtonEnabled)
            if needsThreeButtonSelection {
                guard hasThreeButtonOverlay else {
                    if gesturalEnabled {
                        throw OrbitError.message("Android has an active AOSP gestural navigation overlay, but its AOSP three-button navigation overlay is unavailable. Rebuild the managed guest with NavigationBarMode3ButtonOverlay; startup stopped before changing navigation.")
                    }
                    throw OrbitError.message("Android is using navigation mode \(mode), but its AOSP three-button navigation overlay is unavailable. Rebuild the managed guest with NavigationBarMode3ButtonOverlay; startup stopped before changing navigation.")
                }

                try await client.verifyManagedRootReadinessFence(fence)
                _ = try await client.shell([
                    "cmd", "overlay", "enable-exclusive",
                    "--user", String(user),
                    "--category", Self.threeButtonOverlayPackage
                ], maxOutputBytes: 64 * 1_024)
                usersChanged.append(user)

                try await client.verifyManagedRootReadinessFence(fence)
                let verifiedList = try await client.shell([
                    "cmd", "overlay", "list", "--user", String(user)
                ], maxOutputBytes: 256 * 1_024)
                try Self.validateOverlayList(verifiedList)
                guard Self.isEnabledOverlay(named: Self.threeButtonOverlayPackage, in: verifiedList) else {
                    throw OrbitError.message("Android did not enable its AOSP three-button navigation overlay for user \(user).")
                }
                guard !Self.isEnabledOverlay(named: Self.gesturalOverlayPackage, in: verifiedList) else {
                    throw OrbitError.message("Android kept its AOSP gestural navigation overlay enabled for user \(user) after selecting physical navigation.")
                }

                let verifiedModeOutput = try await client.shell([
                    "cmd", "overlay", "lookup", "--user", String(user),
                    "android", Self.navigationModeResource
                ], maxOutputBytes: 4 * 1_024)
                guard Self.navigationMode(from: verifiedModeOutput) == 0 else {
                    throw OrbitError.message("Android kept a non-three-button navigation mode for user \(user) after selecting the AOSP overlay.")
                }
            }

            usersChecked.append(user)
        }

        try await client.verifyManagedRootReadinessFence(fence)
        return Result(usersChecked: usersChecked, usersChanged: usersChanged)
    }

    /// Parses the scalar output emitted by `cmd overlay lookup` for an
    /// integer resource. The command emits one value for a non-complex
    /// resource; accepting extra lines would make a diagnostic look like a
    /// successful resource lookup.
    static func navigationMode(from output: String) -> Int? {
        guard let value = scalarValue(from: output), let mode = Int(value), (0...2).contains(mode) else {
            return nil
        }
        return mode
    }

    static func booleanResourceValue(from output: String) -> Bool? {
        guard let value = scalarValue(from: output) else { return nil }
        switch value.lowercased() {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }

    static func hasAvailableOverlay(named package: String, in output: String) -> Bool {
        overlayState(named: package, in: output) != nil
    }

    static func isEnabledOverlay(named package: String, in output: String) -> Bool {
        overlayState(named: package, in: output) == "[x]"
    }

    private static func scalarValue(from output: String) -> String? {
        let values = output.split(whereSeparator: \.isNewline).map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        guard values.count == 1 else { return nil }
        return values[0]
    }

    private static func overlayState(named package: String, in output: String) -> String? {
        guard !package.isEmpty else { return nil }
        return output.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            for status in ["[x] ", "[ ] "] {
                guard line.hasPrefix(status) else { continue }
                let candidate = line.dropFirst(status.count)
                guard candidate == Substring(package) else { return nil }
                return String(status.dropLast())
            }
            return nil
        }.first
    }

    private static func validateOverlayList(_ output: String) throws {
        guard output.split(whereSeparator: \.isNewline).contains(where: {
            $0.trimmingCharacters(in: .whitespaces) == "android"
        }) else {
            throw OrbitError.message("Android's overlay list was unavailable during physical navigation setup.")
        }
    }
}
