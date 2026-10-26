import Foundation

/// QA-only input-device override for the managed Android image.
///
/// The selected image currently advertises VirtioInput but does not advertise
/// the guest-side VirtioMouse flags.  The emulator therefore creates no
/// pointer device and Android cannot receive wheel axes.  Enabling the mouse
/// flags alone would also suppress the emulator's automatic multitouch
/// devices, so this opt-in adds those QEMU devices back explicitly.
///
/// This remains disabled by default until the engine's native mixed-input
/// implementation is verified.  It is intentionally scoped to the verified
/// managed distribution and an explicit process environment selector so a
/// normal launch cannot silently change its input topology.
internal enum AndroidRuntimeInputDevicePolicy {
    internal static let environmentKey = "MEOMEOPLAYER_POINTER_TOUCH_QA"
    internal static let enabledValue = "1"
    internal static let featureOverride = "VirtioMouse,VirtioDualModeMouse,-VirtioTablet"
    internal static let multiTouchDeviceNames = (1...11).map {
        "virtio_input_multi_touch_pci_\($0)"
    }

    /// Return launch arguments only for an explicit, managed QA run.
    ///
    /// `-qemu` must be the last emulator-level option.  Every argument after
    /// it is forwarded to QEMU, so this method is called after all ordinary
    /// Android emulator arguments have been assembled.
    internal static func launchArguments(
        isManagedDistribution: Bool,
        environment: [String: String]
    ) -> [String] {
        guard isManagedDistribution,
              environment[environmentKey] == enabledValue else {
            return []
        }

        var arguments = ["-feature", featureOverride, "-qemu"]
        for deviceName in multiTouchDeviceNames {
            arguments += ["-device", deviceName]
        }
        return arguments
    }
}
