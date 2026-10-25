import Foundation

/// A guest-visible GPU identity profile.
///
/// This value controls the renderer and vendor strings exposed to Android
/// compatibility checks. It is deliberately separate from
/// ``DeviceConfiguration.graphics``, which selects the host rendering backend
/// and remains the Host GPU policy. A profile does not emulate a GPU, change
/// driver capabilities, or establish certification or game compatibility.
public struct GuestGPUProfile: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable {
        case automatic
        case low
        case medium
        case high
        case ultra
        case custom

        public var requiresPreset: Bool {
            switch self {
            case .automatic, .custom:
                return false
            case .low, .medium, .high, .ultra:
                return true
            }
        }
    }

    /// A catalog entry is an identity preset, not a hardware-performance
    /// promise. `tier` is a compatibility grouping used by the picker.
    public struct Preset: Codable, Equatable, Hashable, Identifiable, Sendable {
        public let id: String
        public let name: String
        public let tier: Mode
        public let renderer: String
        public let vendor: String
        /// A neutral series label kept for display and catalog provenance. It
        /// is not an API level or a capability declaration.
        public let version: String
        public let asOf: String
        public let sourceURL: String?

        public init(
            id: String,
            name: String,
            tier: Mode,
            renderer: String,
            vendor: String,
            version: String,
            asOf: String = GuestGPUProfile.catalogAsOf,
            sourceURL: String? = nil
        ) {
            self.id = id
            self.name = name
            self.tier = tier
            self.renderer = renderer
            self.vendor = vendor
            self.version = version
            self.asOf = asOf
            self.sourceURL = sourceURL
        }
    }

    /// The validated values that can be passed to the guest identity layer.
    /// The vendor is optional because a custom renderer may deliberately keep
    /// the native host vendor string.
    public struct RendererVendorOverride: Codable, Equatable, Sendable {
        public let renderer: String
        public let vendor: String?

        public init(renderer: String, vendor: String? = nil) {
            self.renderer = renderer
            self.vendor = vendor
        }
    }

    public typealias Override = RendererVendorOverride

    /// The only guest processes that may receive a selected identity.  The
    /// native renderer must keep Android system and unknown processes on its
    /// real identity; this is intentionally a package allowlist rather than a
    /// free-form process or command-line selector.
    public enum IdentityActivation: Equatable, Sendable {
        case automatic
        case inactiveNoTargets
        case targeted(packages: [String], override: RendererVendorOverride)

        public var status: IdentityActivationStatus {
            switch self {
            case .automatic:
                return .automatic
            case .inactiveNoTargets:
                return .inactiveNoTargets
            case .targeted:
                return .targeted
            }
        }

        public var isTargeted: Bool {
            if case .targeted = self { return true }
            return false
        }
    }

    /// This is the requested host activation state. `targeted` does not claim
    /// that native code applied the identity; that requires the separately
    /// verified package-scoped engine declaration and its runtime marker.
    public enum IdentityActivationStatus: String, Codable, Equatable, Sendable {
        case automatic
        case inactiveNoTargets = "inactive_no_targets"
        case targeted
    }

    public var mode: Mode
    /// The selected catalog id. It is retained even while the profile is
    /// automatic or custom, so switching modes does not erase the user's last
    /// selection.
    public var presetID: String?
    /// Inactive custom values are intentionally retained. They are validated
    /// only when `mode == .custom`.
    public var customRenderer: String?
    public var customVendor: String?
    /// Exact Android application package names allowed to receive the
    /// selected renderer/vendor identity. An empty list is the compatibility
    /// value used by profiles written before scoped identity existed.
    public var targetPackages: [String]

    /// Bounds are part of the host/engine environment contract. They prevent
    /// an accidental unbounded colon-separated value from becoming a process
    /// selector and keep the launch environment deterministic.
    public static let maxTargetPackageCount = 32
    public static let maxTargetPackageNameBytes = 255
    public static let maxTargetPackageListBytes = 4_096

    public init(
        mode: Mode = .automatic,
        presetID: String? = nil,
        customRenderer: String? = nil,
        customVendor: String? = nil,
        targetPackages: [String] = []
    ) {
        self.mode = mode
        self.presetID = presetID
        self.customRenderer = customRenderer
        self.customVendor = customVendor
        self.targetPackages = targetPackages
    }

    private enum CodingKeys: String, CodingKey {
        case mode, presetID, customRenderer, customVendor, targetPackages
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = try container.decodeIfPresent(Mode.self, forKey: .mode) ?? .automatic
        presetID = try container.decodeIfPresent(String.self, forKey: .presetID)
        customRenderer = try container.decodeIfPresent(String.self, forKey: .customRenderer)
        customVendor = try container.decodeIfPresent(String.self, forKey: .customVendor)
        // Profiles written before scoped identity existed have no target list.
        // Keep those profiles readable and, crucially, do not infer a global
        // target from the selected legacy renderer/vendor.
        targetPackages = try container.decodeIfPresent([String].self, forKey: .targetPackages) ?? []
    }

    public static let catalogAsOf = "2026-10-23"

    /// The catalog intentionally contains identity strings only. Do not use
    /// these entries to infer the actual Metal/ANGLE capability of the Mac.
    public static let allPresets: [Preset] = [
        // Qualcomm Adreno
        Preset(id: "adreno_610", name: "Adreno (TM) 610", tier: .low, renderer: "Adreno (TM) 610", vendor: "Qualcomm", version: "6xx"),
        Preset(id: "adreno_612", name: "Adreno (TM) 612", tier: .low, renderer: "Adreno (TM) 612", vendor: "Qualcomm", version: "6xx"),
        Preset(id: "adreno_618", name: "Adreno (TM) 618", tier: .medium, renderer: "Adreno (TM) 618", vendor: "Qualcomm", version: "6xx"),
        Preset(id: "adreno_619", name: "Adreno (TM) 619", tier: .medium, renderer: "Adreno (TM) 619", vendor: "Qualcomm", version: "6xx"),
        Preset(id: "adreno_620", name: "Adreno (TM) 620", tier: .medium, renderer: "Adreno (TM) 620", vendor: "Qualcomm", version: "6xx"),
        Preset(id: "adreno_640", name: "Adreno (TM) 640", tier: .high, renderer: "Adreno (TM) 640", vendor: "Qualcomm", version: "6xx"),
        Preset(id: "adreno_650", name: "Adreno (TM) 650", tier: .medium, renderer: "Adreno (TM) 650", vendor: "Qualcomm", version: "6xx"),
        Preset(id: "adreno_660", name: "Adreno (TM) 660", tier: .high, renderer: "Adreno (TM) 660", vendor: "Qualcomm", version: "6xx"),
        Preset(id: "adreno_730", name: "Adreno (TM) 730", tier: .high, renderer: "Adreno (TM) 730", vendor: "Qualcomm", version: "7xx"),
        Preset(id: "adreno_735", name: "Adreno (TM) 735", tier: .high, renderer: "Adreno (TM) 735", vendor: "Qualcomm", version: "7xx"),
        Preset(id: "adreno_740", name: "Adreno (TM) 740", tier: .high, renderer: "Adreno (TM) 740", vendor: "Qualcomm", version: "7xx"),
        Preset(id: "adreno_750", name: "Adreno (TM) 750", tier: .high, renderer: "Adreno (TM) 750", vendor: "Qualcomm", version: "7xx"),
        Preset(id: "adreno_830", name: "Adreno (TM) 830", tier: .ultra, renderer: "Adreno (TM) 830", vendor: "Qualcomm", version: "8xx"),
        Preset(id: "adreno_840", name: "Adreno (TM) 840", tier: .ultra, renderer: "Adreno (TM) 840", vendor: "Qualcomm", version: "8xx"),
        Preset(id: "adreno_850", name: "Adreno (TM) 850", tier: .ultra, renderer: "Adreno (TM) 850", vendor: "Qualcomm", version: "8xx", sourceURL: "https://lists.openwall.net/linux-kernel/2026/09/23/1404"),

        // ARM Mali and Immortalis
        Preset(id: "mali_g57", name: "Mali-G57", tier: .low, renderer: "Mali-G57", vendor: "ARM", version: "G5x"),
        Preset(id: "mali_g68", name: "Mali-G68", tier: .medium, renderer: "Mali-G68", vendor: "ARM", version: "G6x"),
        Preset(id: "mali_g710", name: "Mali-G710", tier: .high, renderer: "Mali-G710", vendor: "ARM", version: "G7xx"),
        Preset(id: "immortalis_g715", name: "Immortalis-G715", tier: .high, renderer: "Immortalis-G715", vendor: "ARM", version: "Immortalis"),
        Preset(id: "mali_g720", name: "Mali-G720", tier: .high, renderer: "Mali-G720", vendor: "ARM", version: "G7xx"),
        Preset(id: "immortalis_g720", name: "Immortalis-G720", tier: .high, renderer: "Immortalis-G720", vendor: "ARM", version: "Immortalis"),
        Preset(id: "immortalis_g925", name: "Immortalis-G925", tier: .ultra, renderer: "Immortalis-G925", vendor: "ARM", version: "G9xx"),
        Preset(id: "mali_g1_ultra_mc12", name: "Mali-G1 Ultra MC12", tier: .ultra, renderer: "Mali-G1 Ultra MC12", vendor: "ARM", version: "G1 Ultra", sourceURL: "https://www.mediatek.com/products/smartphones/mediatek-dimensity-9500"),
        Preset(id: "mali_g2_ultra_nx", name: "Mali-G2 Ultra NX", tier: .ultra, renderer: "Mali-G2 Ultra NX", vendor: "ARM", version: "G2 Ultra", sourceURL: "https://www.mediatek.com/products/smartphones/mediatek-dimensity-9600-pro"),

        // Samsung Xclipse
        Preset(id: "xclipse_920", name: "Xclipse 920", tier: .low, renderer: "Xclipse 920", vendor: "Samsung", version: "Xclipse 9xx"),
        Preset(id: "xclipse_940", name: "Xclipse 940", tier: .medium, renderer: "Xclipse 940", vendor: "Samsung", version: "Xclipse 9xx"),
        Preset(id: "xclipse_950", name: "Xclipse 950", tier: .high, renderer: "Xclipse 950", vendor: "Samsung", version: "Xclipse 9xx"),
        Preset(id: "xclipse_960", name: "Xclipse 960", tier: .ultra, renderer: "Xclipse 960", vendor: "Samsung", version: "Xclipse 9xx", sourceURL: "https://semiconductor.samsung.com/processor/mobile-processor/exynos-2600/")
    ]

    public static func presets(in mode: Mode) -> [Preset] {
        allPresets.filter { $0.tier == mode }
    }

    public static func preset(id: String) -> Preset? {
        let normalizedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return allPresets.first { $0.id == normalizedID }
    }

    /// Returns the explicit product default for a tier. Automatic and custom
    /// modes deliberately have no default catalog identity.
    public static func defaultPreset(for mode: Mode) -> Preset? {
        switch mode {
        case .automatic, .custom:
            return nil
        case .low:
            return preset(id: "adreno_610")
        case .medium:
            return preset(id: "adreno_650")
        case .high:
            return preset(id: "adreno_740")
        case .ultra:
            return preset(id: "adreno_850")
        }
    }

    /// Resolve and validate only the active branch. Automatic keeps the
    /// native guest renderer, while custom accepts Unicode printable text and
    /// an empty vendor to preserve the native vendor.
    public func validatedOverride() throws -> RendererVendorOverride? {
        switch mode {
        case .automatic:
            return nil
        case .custom:
            guard let renderer = try Self.validateCustom(
                customRenderer,
                field: .renderer,
                maximumBytes: 255,
                required: true
            ) else {
                throw GuestGPUProfileValidationError.missingCustomRenderer
            }
            let vendor = try Self.validateCustom(
                customVendor,
                field: .vendor,
                maximumBytes: 128,
                required: false
            )
            return RendererVendorOverride(renderer: renderer, vendor: vendor)
        case .low, .medium, .high, .ultra:
            guard let presetID else {
                throw GuestGPUProfileValidationError.missingPreset(mode: mode)
            }
            guard let preset = Self.preset(id: presetID) else {
                throw GuestGPUProfileValidationError.unknownPreset(id: presetID)
            }
            guard preset.tier == mode else {
                throw GuestGPUProfileValidationError.presetTierMismatch(
                    presetID: preset.id,
                    expected: mode,
                    actual: preset.tier
                )
            }
            return RendererVendorOverride(renderer: preset.renderer, vendor: preset.vendor)
        }
    }

    /// Short alias for callers that describe the operation as resolution.
    public func resolve() throws -> RendererVendorOverride? {
        try validatedOverride()
    }

    /// Validate the package allowlist and return a canonical ordering for the
    /// immutable launch environment. Values are rejected rather than trimmed
    /// or silently deduplicated so a saved profile cannot target a different
    /// process set than the one the user selected.
    public func validatedTargetPackages() throws -> [String] {
        guard targetPackages.count <= Self.maxTargetPackageCount else {
            throw GuestGPUProfileValidationError.tooManyTargetPackages(
                maximum: Self.maxTargetPackageCount
            )
        }

        var seen = Set<String>()
        var validated: [String] = []
        validated.reserveCapacity(targetPackages.count)
        for package in targetPackages {
            guard package.utf8.count <= Self.maxTargetPackageNameBytes,
                  Self.isValidAndroidPackageName(package) else {
                throw GuestGPUProfileValidationError.invalidTargetPackage(package)
            }
            guard seen.insert(package).inserted else {
                throw GuestGPUProfileValidationError.duplicateTargetPackage(package)
            }
            validated.append(package)
        }

        let canonical = validated.sorted()
        guard canonical.joined(separator: ":").utf8.count <= Self.maxTargetPackageListBytes else {
            throw GuestGPUProfileValidationError.targetPackageListTooLong(
                maximumBytes: Self.maxTargetPackageListBytes
            )
        }
        return canonical
    }

    /// Resolve the profile without ever treating a legacy explicit profile as
    /// a global override. A non-empty target list is required before any
    /// renderer/vendor string can be passed to the native scoped layer.
    public func validatedActivation() throws -> IdentityActivation {
        let packages = try validatedTargetPackages()
        guard let override = try validatedOverride() else {
            guard packages.isEmpty else {
                throw GuestGPUProfileValidationError.targetPackagesRequireExplicitProfile
            }
            return .automatic
        }
        guard !packages.isEmpty else { return .inactiveNoTargets }
        return .targeted(packages: packages, override: override)
    }

    private static func isValidAndroidPackageName(_ value: String) -> Bool {
        value.range(
            of: "^[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z0-9_]+)+$",
            options: .regularExpression
        ) != nil
    }

    private enum CustomField: String, Sendable {
        case renderer, vendor
    }

    private static func validateCustom(
        _ rawValue: String?,
        field: CustomField,
        maximumBytes: Int,
        required: Bool
    ) throws -> String? {
        let value = rawValue ?? ""
        let forbiddenSeparators = CharacterSet.controlCharacters.union(.newlines)
        if value.unicodeScalars.contains(where: { scalar in
            forbiddenSeparators.contains(scalar) || scalar.value == 0x2028 || scalar.value == 0x2029
        }) {
            throw GuestGPUProfileValidationError.customValueContainsControlCharacters(field: field.rawValue)
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if required {
                throw GuestGPUProfileValidationError.missingCustomRenderer
            }
            return nil
        }
        guard trimmed.utf8.count <= maximumBytes else {
            throw GuestGPUProfileValidationError.customValueTooLong(field: field.rawValue, maximumBytes: maximumBytes)
        }
        return trimmed
    }
}

public enum GuestGPUProfileValidationError: Error, LocalizedError, Equatable, Sendable {
    case missingPreset(mode: GuestGPUProfile.Mode)
    case unknownPreset(id: String)
    case presetTierMismatch(presetID: String, expected: GuestGPUProfile.Mode, actual: GuestGPUProfile.Mode)
    case missingCustomRenderer
    case customValueContainsControlCharacters(field: String)
    case customValueTooLong(field: String, maximumBytes: Int)
    case invalidTargetPackage(String)
    case duplicateTargetPackage(String)
    case tooManyTargetPackages(maximum: Int)
    case targetPackageListTooLong(maximumBytes: Int)
    case targetPackagesRequireExplicitProfile

    public var errorDescription: String? {
        switch self {
        case let .missingPreset(mode):
            return "GPU mode \(mode.rawValue) needs a matching GPU preset. Choose a preset before saving."
        case let .unknownPreset(id):
            return "The selected GPU preset \(id) is no longer available. Choose another preset or switch to Automatic."
        case let .presetTierMismatch(presetID, expected, actual):
            return "GPU preset \(presetID) belongs to the \(actual.rawValue) tier, but the selected mode is \(expected.rawValue). Choose a matching preset."
        case .missingCustomRenderer:
            return "Custom GPU renderer is required. Enter a renderer name or switch to Automatic."
        case let .customValueContainsControlCharacters(field):
            return "Custom GPU \(field) cannot contain control characters, NUL, or line breaks."
        case let .customValueTooLong(field, maximumBytes):
            return "Custom GPU \(field) is too long. Keep it within \(maximumBytes) UTF-8 bytes."
        case let .invalidTargetPackage(package):
            return "GPU identity target \(package) is not a valid Android application package name."
        case let .duplicateTargetPackage(package):
            return "GPU identity target \(package) is listed more than once. Remove the duplicate target."
        case let .tooManyTargetPackages(maximum):
            return "GPU identity supports at most \(maximum) target application packages."
        case let .targetPackageListTooLong(maximumBytes):
            return "GPU identity target packages exceed the \(maximumBytes)-byte launch limit."
        case .targetPackagesRequireExplicitProfile:
            return "Target application packages require an explicit GPU identity profile; switch from Automatic or clear the targets."
        }
    }
}

/// Compatibility alias for code that treats the catalog as a top-level type.
public typealias GuestGPUProfilePreset = GuestGPUProfile.Preset
