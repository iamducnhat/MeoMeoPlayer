import Foundation

#if canImport(CryptoKit)
import CryptoKit
#endif

/// A user-facing device profile.  The registry describes presentation and AVD
/// defaults only; it does not contain Google certification material or device
/// attestation keys.
public struct DevicePreset: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let brand: String
    public let model: String
    public let avdPreset: String

    public init(id: String, name: String, brand: String, model: String, avdPreset: String) {
        self.id = id
        self.name = name
        self.brand = brand
        self.model = model
        self.avdPreset = avdPreset
    }

    public static let pixel5 = DevicePreset(
        id: "pixel_5",
        name: "Pixel 5",
        brand: "Google",
        model: "Pixel 5",
        avdPreset: "pixel_5"
    )

    public static let pixel7 = DevicePreset(
        id: "pixel_7",
        name: "Pixel 7",
        brand: "Google",
        model: "Pixel 7",
        avdPreset: "pixel_7"
    )

    public static let samsungGalaxyS22 = DevicePreset(
        id: "samsung_galaxy_s22",
        name: "Galaxy S22",
        brand: "Samsung",
        model: "SM-S901B",
        avdPreset: "galaxy_s22"
    )

    public static let xiaomi13 = DevicePreset(
        id: "xiaomi_13",
        name: "Xiaomi 13",
        brand: "Xiaomi",
        model: "2211133G",
        avdPreset: "xiaomi_13"
    )

    public static let onePlus10Pro = DevicePreset(
        id: "oneplus_10_pro",
        name: "OnePlus 10 Pro",
        brand: "OnePlus",
        model: "NE2213",
        avdPreset: "oneplus_10_pro"
    )

    public static let motorolaEdge30 = DevicePreset(
        id: "motorola_edge_30",
        name: "Motorola Edge 30",
        brand: "Motorola",
        model: "XT2203-1",
        avdPreset: "motorola_edge_30"
    )

    /// The built-in profiles are descriptive presets, not claims that the
    /// corresponding physical device or Google services are emulated.
    public static let all: [DevicePreset] = [
        .pixel5,
        .pixel7,
        .samsungGalaxyS22,
        .xiaomi13,
        .onePlus10Pro,
        .motorolaEdge30
    ]

    public static func preset(id: String) -> DevicePreset? {
        all.first { $0.id == id || $0.avdPreset == id }
    }
}

/// Deterministic helpers for identifiers that belong to a virtual instance.
/// These values are format-valid local values; they do not create a modem,
/// allocate a GSMA TAC, or provide a hardware-backed attestation identity.
public enum IdentityTools {
    public static func generateIMEI(seed: Data, tac: String? = nil) -> String {
        let tacDigits = normalizedTAC(tac)
        let digest = digest(seed: seed, namespace: "orbit-imei")
        let serial = decimalValue(digest, count: 4) % 1_000_000
        let base = tacDigits + decimalString(serial, width: 6)
        return base + String(luhnCheckDigit(for: base))
    }

    public static func generateIMEISV(seed: Data, tac: String? = nil) -> String {
        let tacDigits = normalizedTAC(tac)
        let digest = digest(seed: seed, namespace: "orbit-imeisv")
        let serial = decimalValue(digest, count: 4) % 1_000_000
        let svn = decimalValue(Array(digest.dropFirst(4)), count: 2) % 100
        return tacDigits + decimalString(serial, width: 6) + decimalString(svn, width: 2)
    }

    public static func validateIMEI(_ value: String) -> Bool {
        let digits = Array(value)
        guard digits.count == 15, digits.allSatisfy({ $0.isNumber }) else { return false }
        let base = String(digits.dropLast())
        guard let expected = Int(String(digits.last!)) else { return false }
        return luhnCheckDigit(for: base) == expected
    }

    public static func validateIMEISV(_ value: String) -> Bool {
        let digits = Array(value)
        return digits.count == 16 && digits.allSatisfy({ $0.isNumber })
    }

    public static func generateSerial(seed: Data, preset: DevicePreset) -> String {
        let digest = digest(seed: seed, namespace: "orbit-serial-\(preset.id)")
        let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        var number = digest.prefix(8).reduce(UInt64(0)) { partial, byte in
            (partial &* 257) &+ UInt64(byte)
        }
        var suffix = ""
        for _ in 0..<10 {
            suffix.append(alphabet[Int(number % UInt64(alphabet.count))])
            number /= UInt64(alphabet.count)
        }
        return "MEOMEO-" + String(suffix.reversed())
    }

    public static func generateLocalMAC(seed: Data, kind: String) -> String {
        var bytes = Array(digest(seed: seed, namespace: "orbit-mac-\(kind)").prefix(6))
        // Locally administered, unicast address.  It is not derived from the
        // host NIC address and is stable for the same seed and interface kind.
        bytes[0] = (bytes[0] & 0xFC) | 0x02
        return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    public static func validateMAC(_ value: String) -> Bool {
        let pieces = value.split(separator: ":", omittingEmptySubsequences: false)
        guard pieces.count == 6 else { return false }
        return pieces.allSatisfy { piece in
            piece.count == 2 && piece.allSatisfy { $0.isHexDigit }
        }
    }

    public static func applyPreset(_ preset: DevicePreset, to identity: DeviceIdentity) -> DeviceIdentity {
        var result = identity
        result.presetID = preset.id
        result.brand = preset.brand
        result.manufacturer = preset.brand
        result.marketingName = preset.name
        result.model = preset.model
        return result
    }

    private static func normalizedTAC(_ value: String?) -> String {
        let digits = (value ?? "").filter(\.isNumber)
        if digits.count == 8 {
            return digits
        }
        // This intentionally uses an unallocated-looking virtual prefix.  It
        // is only a format placeholder until a real modem allocation exists.
        return "00000000"
    }

    private static func decimalValue(_ bytes: [UInt8], count: Int) -> Int {
        bytes.prefix(count).reduce(0) { ($0 &* 257) &+ Int($1) }
    }

    private static func decimalString(_ value: Int, width: Int) -> String {
        let string = String(value)
        return String(repeating: "0", count: max(0, width - string.count)) + string
    }

    private static func luhnCheckDigit(for base: String) -> Int {
        let digits = base.compactMap { Int(String($0)) }
        guard digits.count == base.count else { return 0 }
        var sum = 0
        for (index, digit) in digits.enumerated() {
            let fromRight = digits.count - index
            let value: Int
            if fromRight % 2 == 1 {
                let doubled = digit * 2
                value = doubled > 9 ? doubled - 9 : doubled
            } else {
                value = digit
            }
            sum += value
        }
        return (10 - (sum % 10)) % 10
    }

    private static func digest(seed: Data, namespace: String) -> [UInt8] {
        var input = Data(namespace.utf8)
        input.append(0)
        input.append(seed)
        #if canImport(CryptoKit)
        return Array(SHA256.hash(data: input))
        #else
        // The package is macOS-only, but keeping a small deterministic
        // fallback makes this source usable by lightweight tooling too.
        var state: UInt64 = 0xcbf29ce484222325
        for byte in input {
            state ^= UInt64(byte)
            state = state &* 0x100000001b3
        }
        return (0..<32).map { index in
            state = state &* 0x9e3779b97f4a7c15 &+ UInt64(index)
            return UInt8(truncatingIfNeeded: state >> ((index % 8) * 8))
        }
        #endif
    }
}

public extension DeviceIdentity {
    /// Creates a fresh virtual identity for a preset.  Calling this method
    /// again intentionally produces a different identity.
    static func generated(preset: DevicePreset) -> DeviceIdentity {
        let seed = Data(UUID().uuidString.utf8)
        var identity = IdentityTools.applyPreset(preset, to: DeviceIdentity())
        identity.serial = IdentityTools.generateSerial(seed: seed, preset: preset)
        identity.imei1 = IdentityTools.generateIMEI(seed: seed, tac: "00000000")
        identity.imei2 = IdentityTools.generateIMEI(seed: Data(seed + Data([0x02])), tac: "00000000")
        identity.imeisv = IdentityTools.generateIMEISV(seed: seed, tac: "00000000")
        identity.wifiMAC = IdentityTools.generateLocalMAC(seed: seed, kind: "wifi")
        identity.bluetoothMAC = IdentityTools.generateLocalMAC(seed: seed, kind: "bluetooth")
        identity.epoch = 1
        return identity
    }

    mutating func applyPreset(_ preset: DevicePreset) {
        self = IdentityTools.applyPreset(preset, to: self)
    }
}

public enum DeviceConfigurationField: String, Codable, CaseIterable, Sendable {
    case cpuCount, memoryMB, diskGB, imagePackage, devicePreset
    case displayWidth, displayHeight, displayDPI, fontScale, maxFPS, graphics, gpuProfile
    case rootEnabled, writableSystem, quickBoot
    case audioEnabled, microphoneEnabled, cameraEnabled, clipboardEnabled
    case keepAwake, showDeviceFrame, launchAtLogin, openPlayerOnStart
    case proxy, dnsServers, locale, timeZone, networkSpeed, networkLatency
    case windowScale, keyMappingEnabled, keyMappings, advanced

    public var requiresStopped: Bool {
        switch self {
        case .cpuCount, .memoryMB, .diskGB, .imagePackage, .devicePreset,
             .displayWidth, .displayHeight, .displayDPI, .fontScale, .maxFPS, .graphics, .gpuProfile,
             .rootEnabled, .writableSystem, .quickBoot, .locale, .timeZone,
             .networkSpeed, .networkLatency, .advanced:
            return true
        case .audioEnabled, .microphoneEnabled, .cameraEnabled, .clipboardEnabled,
             .keepAwake, .showDeviceFrame, .launchAtLogin,
             .openPlayerOnStart, .proxy, .dnsServers, .windowScale,
             .keyMappingEnabled, .keyMappings:
            return false
        }
    }
}

public enum DeviceConfigurationValidationError: Error, LocalizedError, Equatable, Sendable {
    case invalidValue(field: DeviceConfigurationField, value: String, allowed: String)
    case invalidGPUProfile(GuestGPUProfileValidationError)
    case logicalWorkspaceTooSmall(widthDP: Double, heightDP: Double, minimumDP: Double)
    case invalidKeyMapping(row: Int, key: String, issue: KeyMappingValidationIssue)
    case requiresStopped(fields: [DeviceConfigurationField], phase: DevicePhase)

    public var errorDescription: String? {
        switch self {
        case let .invalidValue(field, value, allowed):
            if field == .memoryMB, let memoryMB = Int(value) {
                if memoryMB < DeviceConfiguration.minimumMemoryMB {
                    return "Android needs at least 1 GB of memory to start. The current setting is \(value) MB; choose \(DeviceConfiguration.minimumMemoryMB) MB or more, then try again."
                }
                if memoryMB > DeviceConfiguration.memoryMBRange.upperBound {
                    return "Android supports at most \(DeviceConfiguration.memoryMBRange.upperBound) MB of memory. The current setting is \(value) MB; choose \(DeviceConfiguration.memoryMBRange.upperBound) MB or less, then try again."
                }
            }
            switch field {
            case .displayWidth:
                return "Display width must be between \(DeviceConfiguration.displayWidthRange.lowerBound) and \(DeviceConfiguration.displayWidthRange.upperBound) pixels. The current value is \(value)."
            case .displayHeight:
                return "Display height must be between \(DeviceConfiguration.displayHeightRange.lowerBound) and \(DeviceConfiguration.displayHeightRange.upperBound) pixels. The current value is \(value)."
            case .displayDPI:
                return "Display DPI must be between \(DeviceConfiguration.displayDPIRange.lowerBound) and \(DeviceConfiguration.displayDPIRange.upperBound). The current value is \(value)."
            case .fontScale:
                return "Font scale must be between \(DeviceConfiguration.fontScaleRange.lowerBound) and \(DeviceConfiguration.fontScaleRange.upperBound). The current value is \(value)."
            case .timeZone:
                return "Time zone must be a valid IANA identifier or empty. The current value is \(value)."
            default:
                break
            }
            return "Invalid \(field.rawValue)=\(value); allowed \(allowed)."
        case let .invalidGPUProfile(error):
            return "GPU profile is invalid: \(error.localizedDescription)"
        case let .logicalWorkspaceTooSmall(widthDP, heightDP, minimumDP):
            let width = String(format: "%.1f", widthDP)
            let height = String(format: "%.1f", heightDP)
            let minimum = String(format: "%.1f", minimumDP)
            return "The selected resolution and DPI leave an Android workspace of \(width) × \(height) dp. MeoMeoPlayer needs at least \(minimum) dp on each edge. Increase the resolution or lower the DPI."
        case let .invalidKeyMapping(row, _, issue):
            switch issue {
            case .requiresSingleCharacter:
                return "Keyboard mapping row \(row) needs exactly one character. Use a literal space for the space key; labels such as \"Space\" are not accepted."
            case let .duplicate(ofRow):
                return "Keyboard mapping row \(row) duplicates row \(ofRow) when keys are matched case-insensitively. Choose a different character."
            case .coordinatesMustBeFinite:
                return "Keyboard mapping row \(row) needs finite x and y coordinates."
            }
        case let .requiresStopped(fields, phase):
            let names = fields.map(\.userFacingName).joined(separator: ", ")
            return "Changing \(names) requires a stopped device; current phase is \(phase.rawValue)."
        }
    }
}

private extension DeviceConfigurationField {
    var userFacingName: String {
        switch self {
        case .displayWidth: return "display width"
        case .displayHeight: return "display height"
        case .displayDPI: return "display DPI"
        case .fontScale: return "font scale"
        case .gpuProfile: return "guest GPU profile"
        default: return rawValue
        }
    }
}

public enum KeyMappingValidationIssue: Equatable, Sendable {
    case requiresSingleCharacter
    case duplicate(ofRow: Int)
    case coordinatesMustBeFinite
}

public extension DeviceConfiguration {
    /// Android's supported user-facing font scale envelope. Values outside it
    /// are rejected so a profile cannot silently turn an accessibility choice
    /// into a different runtime value.
    static var defaultFontScale: Double { 1.0 }
    static var fontScaleRange: ClosedRange<Double> { 0.85...2.0 }
    static var fontScaleOptions: [Double] { [0.85, 1.0, 1.15, 1.3, 1.5, 1.75, 2.0] }

    static func fontScaleLabel(_ value: Double) -> String {
        "\(Int((value * 100.0).rounded()))%"
    }

    /// The settings provider accepts a decimal value. Keep serialization
    /// locale-independent so a comma-decimal locale cannot write an invalid
    /// Android setting.
    static func serializedFontScale(_ value: Double) -> String {
        String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    static var cpuCountRange: ClosedRange<Int> { 1...32 }
    /// Android's common AVD configuration floor. Keep this explicit so a
    /// value accepted by validation is the same value written to config.ini;
    /// the runtime must not silently increase an accepted request.
    static var minimumMemoryMB: Int { 1_024 }
    static var memoryMBRange: ClosedRange<Int> { minimumMemoryMB...131_072 }
    static var diskGBRange: ClosedRange<Int> { 4...2_048 }
    static var displayWidthRange: ClosedRange<Int> { 320...7_680 }
    static var displayHeightRange: ClosedRange<Int> { 240...4_320 }
    static var displayDPIRange: ClosedRange<Int> { 72...640 }
    /// The smallest logical edge in the documented MeoMeoHome support
    /// envelope. This is a product layout policy, not an Android platform
    /// restriction: the framework may boot smaller displays, but MeoMeoHome
    /// cannot provide its native touch targets and launcher controls there.
    static var minimumLogicalWorkspaceDP: Double { 225.0 }
    static var maxFPSRange: ClosedRange<Int> { 1...240 }
    static var windowScaleRange: ClosedRange<Double> { 0.5...3.0 }

    func validationErrors() -> [DeviceConfigurationValidationError] {
        var errors: [DeviceConfigurationValidationError] = []
        func check(_ field: DeviceConfigurationField, _ value: Int, _ range: ClosedRange<Int>) {
            guard range.contains(value) == false else { return }
            errors.append(.invalidValue(field: field, value: String(value), allowed: "\(range.lowerBound)...\(range.upperBound)"))
        }
        check(.cpuCount, cpuCount, Self.cpuCountRange)
        check(.memoryMB, memoryMB, Self.memoryMBRange)
        check(.diskGB, diskGB, Self.diskGBRange)
        check(.displayWidth, displayWidth, Self.displayWidthRange)
        check(.displayHeight, displayHeight, Self.displayHeightRange)
        check(.displayDPI, displayDPI, Self.displayDPIRange)
        if fontScale.isFinite == false || Self.fontScaleRange.contains(fontScale) == false {
            errors.append(.invalidValue(
                field: .fontScale,
                value: String(fontScale),
                allowed: "0.85...2.0"
            ))
        }
        // AndroidRuntime omits -timezone for an empty value and otherwise
        // accepts the same Foundation time-zone identifiers. Validate here so
        // a bad value cannot be saved only to fail on the next launch.
        if timeZone.isEmpty == false && TimeZone(identifier: timeZone) == nil {
            errors.append(.invalidValue(
                field: .timeZone,
                value: timeZone,
                allowed: "an IANA identifier or empty"
            ))
        }
        let displayValuesAreValid = Self.displayWidthRange.contains(displayWidth)
                && Self.displayHeightRange.contains(displayHeight)
                && Self.displayDPIRange.contains(displayDPI)
        if displayValuesAreValid {
            let logicalWidthDP = Double(displayWidth) * 160.0 / Double(displayDPI)
            let logicalHeightDP = Double(displayHeight) * 160.0 / Double(displayDPI)
            if min(logicalWidthDP, logicalHeightDP) < Self.minimumLogicalWorkspaceDP {
                errors.append(.logicalWorkspaceTooSmall(
                    widthDP: logicalWidthDP,
                    heightDP: logicalHeightDP,
                    minimumDP: Self.minimumLogicalWorkspaceDP
                ))
            }
        }
        check(.maxFPS, maxFPS, Self.maxFPSRange)
        do {
            _ = try gpuProfile.validatedActivation()
        } catch let error as GuestGPUProfileValidationError {
            errors.append(.invalidGPUProfile(error))
        } catch {
            // `validatedActivation()` exposes the typed profile and target
            // package errors. Keep validation total if that contract grows.
            errors.append(.invalidValue(field: .gpuProfile, value: "invalid", allowed: "a valid GPU profile"))
        }
        if Self.windowScaleRange.contains(windowScale) == false {
            errors.append(.invalidValue(field: .windowScale, value: String(windowScale), allowed: "0.5...3.0"))
        }
        if imagePackage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append(.invalidValue(field: .imagePackage, value: "empty", allowed: "a system-image package"))
        }
        var seenMappingKeys: [String: Int] = [:]
        for (index, mapping) in keyMappings.enumerated() {
            let row = index + 1
            if mapping.x.isFinite == false || mapping.y.isFinite == false {
                errors.append(.invalidKeyMapping(row: row, key: mapping.key, issue: .coordinatesMustBeFinite))
            }
            guard mapping.key.count == 1 else {
                errors.append(.invalidKeyMapping(row: row, key: mapping.key, issue: .requiresSingleCharacter))
                continue
            }
            let matchingKey = mapping.key.lowercased()
            if let firstRow = seenMappingKeys[matchingKey] {
                errors.append(.invalidKeyMapping(row: row, key: mapping.key, issue: .duplicate(ofRow: firstRow)))
            } else {
                seenMappingKeys[matchingKey] = row
            }
        }
        return errors
    }

    func validate() throws {
        if let error = validationErrors().first {
            throw error
        }
    }

    func changedFields(from old: DeviceConfiguration) -> [DeviceConfigurationField] {
        var fields: [DeviceConfigurationField] = []
        if cpuCount != old.cpuCount { fields.append(.cpuCount) }
        if memoryMB != old.memoryMB { fields.append(.memoryMB) }
        if diskGB != old.diskGB { fields.append(.diskGB) }
        if imagePackage != old.imagePackage { fields.append(.imagePackage) }
        if devicePreset != old.devicePreset { fields.append(.devicePreset) }
        if displayWidth != old.displayWidth { fields.append(.displayWidth) }
        if displayHeight != old.displayHeight { fields.append(.displayHeight) }
        if displayDPI != old.displayDPI { fields.append(.displayDPI) }
        if fontScale != old.fontScale { fields.append(.fontScale) }
        if maxFPS != old.maxFPS { fields.append(.maxFPS) }
        if graphics != old.graphics { fields.append(.graphics) }
        if gpuProfile != old.gpuProfile { fields.append(.gpuProfile) }
        if rootEnabled != old.rootEnabled { fields.append(.rootEnabled) }
        if writableSystem != old.writableSystem { fields.append(.writableSystem) }
        if quickBoot != old.quickBoot { fields.append(.quickBoot) }
        if audioEnabled != old.audioEnabled { fields.append(.audioEnabled) }
        if microphoneEnabled != old.microphoneEnabled { fields.append(.microphoneEnabled) }
        if cameraEnabled != old.cameraEnabled { fields.append(.cameraEnabled) }
        if clipboardEnabled != old.clipboardEnabled { fields.append(.clipboardEnabled) }
        if keepAwake != old.keepAwake { fields.append(.keepAwake) }
        if showDeviceFrame != old.showDeviceFrame { fields.append(.showDeviceFrame) }
        if launchAtLogin != old.launchAtLogin { fields.append(.launchAtLogin) }
        if openPlayerOnStart != old.openPlayerOnStart { fields.append(.openPlayerOnStart) }
        if proxy != old.proxy { fields.append(.proxy) }
        if dnsServers != old.dnsServers { fields.append(.dnsServers) }
        if locale != old.locale { fields.append(.locale) }
        if timeZone != old.timeZone { fields.append(.timeZone) }
        if networkSpeed != old.networkSpeed { fields.append(.networkSpeed) }
        if networkLatency != old.networkLatency { fields.append(.networkLatency) }
        if windowScale != old.windowScale { fields.append(.windowScale) }
        if keyMappingEnabled != old.keyMappingEnabled { fields.append(.keyMappingEnabled) }
        if keyMappings != old.keyMappings { fields.append(.keyMappings) }
        if advanced != old.advanced { fields.append(.advanced) }
        return fields
    }

    func validateChange(from old: DeviceConfiguration, phase: DevicePhase) throws {
        try validate()
        guard phase.isActive else { return }
        let blocked = changedFields(from: old).filter(\.requiresStopped)
        if blocked.isEmpty == false {
            throw DeviceConfigurationValidationError.requiresStopped(fields: blocked, phase: phase)
        }
    }
}
