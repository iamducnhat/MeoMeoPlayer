import Foundation

/// Input-device launch policy for a managed Android image.
///
/// A package without a verified input-topology promotion remains stock. The
/// environment selector is retained only as an explicit managed QA A/B path;
/// it is not a production capability claim.
internal enum AndroidRuntimeInputDevicePolicy {
    internal static let environmentKey = "MEOMEOPLAYER_POINTER_TOUCH_QA"
    internal static let enabledValue = "1"
    internal static let featureOverride = "VirtioMouse,VirtioDualModeMouse,-VirtioTablet"
    internal static let multiTouchDeviceNames = (1...11).map {
        "virtio_input_multi_touch_pci_\($0)"
    }

    /// Return arguments for a verified contract or an explicit managed QA A/B.
    /// `-qemu` must be the last emulator-level option because every argument
    /// after it is forwarded to QEMU.
    internal static func launchArguments(
        contract: AndroidRuntimeInputDeviceContract,
        isManagedDistribution: Bool,
        environment: [String: String]
    ) -> [String] {
        guard isManagedDistribution else { return [] }

        switch contract {
        case .stock:
            guard environment[environmentKey] == enabledValue else {
                return []
            }
            return explicitMixedInputArguments()
        case .explicitMixedInputV1:
            return explicitMixedInputArguments()
        case .nativeMixedInputV1:
            // The native engine owns the touch devices. Adding explicit
            // -device entries here would create duplicate contacts.
            return ["-feature", featureOverride, "-qemu"]
        }
    }

    /// Compatibility overload for existing QA callers. Legacy callers have
    /// no verified contract and therefore remain on the stock path unless
    /// they explicitly opt into the managed QA selector.
    internal static func launchArguments(
        isManagedDistribution: Bool,
        environment: [String: String]
    ) -> [String] {
        launchArguments(
            contract: .stock,
            isManagedDistribution: isManagedDistribution,
            environment: environment
        )
    }

    private static func explicitMixedInputArguments() -> [String] {
        var arguments = ["-feature", featureOverride, "-qemu"]
        for deviceName in multiTouchDeviceNames {
            arguments += ["-device", deviceName]
        }
        return arguments
    }
}
