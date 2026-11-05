import Foundation

public enum DevicePhase: String, Codable, Sendable, CaseIterable {
    case stopped, preparing, starting, booting, running, paused, stopping, failed
    public var title: String { rawValue.capitalized }
    public var isActive: Bool { [.preparing, .starting, .booting, .running, .paused, .stopping].contains(self) }
}

public struct DeviceInstance: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var lastOpenedAt: Date?
    public var configuration: DeviceConfiguration
    public var identity: DeviceIdentity
    public var avdName: String
    public var notes: String
    public var isFavorite: Bool

    public init(id: UUID = UUID(), name: String = "Android Device", configuration: DeviceConfiguration = .init(), identity: DeviceIdentity = .init()) {
        self.id = id; self.name = name; self.createdAt = Date(); self.lastOpenedAt = nil
        self.configuration = configuration; self.identity = identity
        self.avdName = "orbit_" + id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        self.notes = ""; self.isFavorite = false
    }
}

public struct DeviceConfiguration: Codable, Equatable, Sendable {
    public var cpuCount = 4
    public var memoryMB = 4096
    public var diskGB = 16
    public var imagePackage = "meomeoplayer;android-16;arm64-v8a"
    public var devicePreset = "pixel_5"
    public var displayWidth = 1600
    public var displayHeight = 900
    public var displayDPI = 240
    /// Android's user-facing system font scale. This is applied through the
    /// private, session-bound ADB client after boot and read back before the
    /// device is reported ready.
    public var fontScale = 1.0
    public var maxFPS = 60
    #if os(macOS) && arch(arm64)
    public var graphics = "host"
    #else
    public var graphics = "auto"
    #endif
    /// Guest-visible renderer identity. This remains separate from
    /// `graphics`, which selects the host rendering backend.
    public var gpuProfile = GuestGPUProfile()
    public var rootEnabled = true
    public var writableSystem = false
    /// New devices cold boot by default to avoid retaining a multi-gigabyte
    /// guest RAM snapshot. Existing profiles decode their saved preference;
    /// Quick Boot remains an explicit option for faster subsequent starts.
    public var quickBoot = false
    public var audioEnabled = true
    public var microphoneEnabled = false
    public var cameraEnabled = false
    public var clipboardEnabled = true
    public var keepAwake = true
    public var showDeviceFrame = false
    public var launchAtLogin = false
    public var openPlayerOnStart = true
    public var proxy = ""
    public var dnsServers = ""
    public var locale = "en-US"
    public var timeZone = "Asia/Ho_Chi_Minh"
    public var networkSpeed = "full"
    public var networkLatency = "none"
    public var windowScale = 1.0
    public var keyMappingEnabled = false
    public var keyMappings: [KeyMapping] = []
    public var advanced: [String: JSONValue] = [:]
    public init() {}

    private enum CodingKeys: String, CodingKey {
        case cpuCount, memoryMB, diskGB, imagePackage, devicePreset
        case displayWidth, displayHeight, displayDPI, fontScale, maxFPS, graphics, gpuProfile
        case rootEnabled, writableSystem, quickBoot
        case audioEnabled, microphoneEnabled, cameraEnabled, clipboardEnabled
        case keepAwake, showDeviceFrame, launchAtLogin, openPlayerOnStart
        case proxy, dnsServers, locale, timeZone, networkSpeed, networkLatency
        case windowScale, keyMappingEnabled, keyMappings, advanced
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cpuCount = try container.decode(Int.self, forKey: .cpuCount)
        memoryMB = try container.decode(Int.self, forKey: .memoryMB)
        diskGB = try container.decode(Int.self, forKey: .diskGB)
        imagePackage = try container.decode(String.self, forKey: .imagePackage)
        devicePreset = try container.decode(String.self, forKey: .devicePreset)
        displayWidth = try container.decode(Int.self, forKey: .displayWidth)
        displayHeight = try container.decode(Int.self, forKey: .displayHeight)
        displayDPI = try container.decode(Int.self, forKey: .displayDPI)
        // Profiles written before the font-scale contract deliberately retain
        // the previous effective behavior: Android used its default 1.0 scale.
        // A stale advanced-catalog value is not migrated because that value was
        // configOnly and was never applied to Android.
        fontScale = try container.decodeIfPresent(Double.self, forKey: .fontScale) ?? Self.defaultFontScale
        maxFPS = try container.decode(Int.self, forKey: .maxFPS)
        graphics = try container.decode(String.self, forKey: .graphics)
        // Profiles created before guest GPU identity selection use the native
        // renderer identity and must remain readable without migration.
        gpuProfile = try container.decodeIfPresent(GuestGPUProfile.self, forKey: .gpuProfile) ?? GuestGPUProfile()
        rootEnabled = try container.decode(Bool.self, forKey: .rootEnabled)
        writableSystem = try container.decode(Bool.self, forKey: .writableSystem)
        quickBoot = try container.decode(Bool.self, forKey: .quickBoot)
        audioEnabled = try container.decode(Bool.self, forKey: .audioEnabled)
        microphoneEnabled = try container.decode(Bool.self, forKey: .microphoneEnabled)
        cameraEnabled = try container.decode(Bool.self, forKey: .cameraEnabled)
        clipboardEnabled = try container.decode(Bool.self, forKey: .clipboardEnabled)
        keepAwake = try container.decode(Bool.self, forKey: .keepAwake)
        showDeviceFrame = try container.decode(Bool.self, forKey: .showDeviceFrame)
        launchAtLogin = try container.decode(Bool.self, forKey: .launchAtLogin)
        openPlayerOnStart = try container.decode(Bool.self, forKey: .openPlayerOnStart)
        proxy = try container.decode(String.self, forKey: .proxy)
        dnsServers = try container.decode(String.self, forKey: .dnsServers)
        locale = try container.decode(String.self, forKey: .locale)
        timeZone = try container.decode(String.self, forKey: .timeZone)
        networkSpeed = try container.decode(String.self, forKey: .networkSpeed)
        networkLatency = try container.decode(String.self, forKey: .networkLatency)
        windowScale = try container.decode(Double.self, forKey: .windowScale)
        keyMappingEnabled = try container.decode(Bool.self, forKey: .keyMappingEnabled)
        keyMappings = try container.decode([KeyMapping].self, forKey: .keyMappings)
        advanced = try container.decode([String: JSONValue].self, forKey: .advanced)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(cpuCount, forKey: .cpuCount)
        try container.encode(memoryMB, forKey: .memoryMB)
        try container.encode(diskGB, forKey: .diskGB)
        try container.encode(imagePackage, forKey: .imagePackage)
        try container.encode(devicePreset, forKey: .devicePreset)
        try container.encode(displayWidth, forKey: .displayWidth)
        try container.encode(displayHeight, forKey: .displayHeight)
        try container.encode(displayDPI, forKey: .displayDPI)
        try container.encode(fontScale, forKey: .fontScale)
        try container.encode(maxFPS, forKey: .maxFPS)
        try container.encode(graphics, forKey: .graphics)
        try container.encode(gpuProfile, forKey: .gpuProfile)
        try container.encode(rootEnabled, forKey: .rootEnabled)
        try container.encode(writableSystem, forKey: .writableSystem)
        try container.encode(quickBoot, forKey: .quickBoot)
        try container.encode(audioEnabled, forKey: .audioEnabled)
        try container.encode(microphoneEnabled, forKey: .microphoneEnabled)
        try container.encode(cameraEnabled, forKey: .cameraEnabled)
        try container.encode(clipboardEnabled, forKey: .clipboardEnabled)
        try container.encode(keepAwake, forKey: .keepAwake)
        try container.encode(showDeviceFrame, forKey: .showDeviceFrame)
        try container.encode(launchAtLogin, forKey: .launchAtLogin)
        try container.encode(openPlayerOnStart, forKey: .openPlayerOnStart)
        try container.encode(proxy, forKey: .proxy)
        try container.encode(dnsServers, forKey: .dnsServers)
        try container.encode(locale, forKey: .locale)
        try container.encode(timeZone, forKey: .timeZone)
        try container.encode(networkSpeed, forKey: .networkSpeed)
        try container.encode(networkLatency, forKey: .networkLatency)
        try container.encode(windowScale, forKey: .windowScale)
        try container.encode(keyMappingEnabled, forKey: .keyMappingEnabled)
        try container.encode(keyMappings, forKey: .keyMappings)
        try container.encode(advanced, forKey: .advanced)
    }
}

public struct DeviceIdentity: Codable, Equatable, Sendable {
    public var presetID = "pixel_5"
    public var isCustom = false
    public var brand = "Google"
    public var manufacturer = "Google"
    public var marketingName = "Pixel 5"
    public var model = "Pixel 5"
    public var serial = ""
    public var imei1 = ""
    public var imei2 = ""
    public var imeisv = ""
    public var phoneNumber = ""
    public var iccid = ""
    public var imsi = ""
    public var mcc = "452"
    public var mnc = "04"
    public var operatorName = ""
    public var wifiMAC = ""
    public var bluetoothMAC = ""
    public var epoch = 1
    public init() {}
}

public struct KeyMapping: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var key: String
    public var x: Double
    public var y: Double
    public var label: String
    public init(id: UUID = UUID(), key: String, x: Double, y: Double, label: String = "") {
        self.id = id; self.key = key; self.x = x; self.y = y; self.label = label
    }
}

public enum JSONValue: Codable, Equatable, Sendable {
    case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else { self = .array(try c.decode([JSONValue].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    public var displayValue: String {
        switch self {
        case .string(let s): return s
        case .number(let n): return n == n.rounded() ? String(format: "%.0f", n) : String(n)
        case .bool(let b): return b ? "true" : "false"
        case .null: return "Not set"
        default:
            let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
            return (try? e.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        }
    }
}

public struct ActivityEntry: Identifiable, Codable, Equatable, Sendable {
    public var id = UUID()
    public var date = Date()
    public var deviceID: UUID?
    public var level: String
    public var message: String
    public init(deviceID: UUID? = nil, level: String = "info", message: String) {
        self.deviceID = deviceID; self.level = level; self.message = message
    }
}

public struct SDKInstallation: Codable, Equatable, Sendable {
    public var root: URL
    public var emulator: URL
    public var adb: URL
    public var avdmanager: URL?
    public var sdkmanager: URL?
    public init(root: URL, emulator: URL, adb: URL, avdmanager: URL? = nil, sdkmanager: URL? = nil) {
        self.root = root; self.emulator = emulator; self.adb = adb
        self.avdmanager = avdmanager; self.sdkmanager = sdkmanager
    }
}

public struct AndroidSystemImage: Identifiable, Codable, Equatable, Sendable {
    public var id: String { package }
    public var package: String
    public var apiLevel: Int
    public var variant: String
    public var abi: String
    public var directory: URL
    public var supportsRoot: Bool { !variant.contains("playstore") }
    public init(package: String, apiLevel: Int, variant: String, abi: String, directory: URL) {
        self.package = package; self.apiLevel = apiLevel; self.variant = variant; self.abi = abi; self.directory = directory
    }
}

public struct RuntimeSession: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID { deviceID }
    public var deviceID: UUID
    public var processID: Int32
    public var consolePort: Int
    public var grpcPort: Int
    public var adbServerPort: Int
    public var adbSerial: String
    public var epoch: UUID
    public var startedAt: Date
    /// Per-launch Mach service. Nil means the existing RGBA capture transport.
    /// Persist the exact random namespace across player reconnection; a PID or
    /// port number alone must never select another instance's surface stream.
    public var surfaceServiceName: String?
    public init(deviceID: UUID, processID: Int32, consolePort: Int, grpcPort: Int, adbServerPort: Int = 5037, epoch: UUID = UUID(), startedAt: Date = Date(), surfaceServiceName: String? = nil) {
        self.deviceID = deviceID; self.processID = processID; self.consolePort = consolePort; self.grpcPort = grpcPort
        self.adbSerial = "emulator-\(consolePort)"; self.epoch = epoch; self.startedAt = startedAt
        self.adbServerPort = adbServerPort
        self.surfaceServiceName = surfaceServiceName
    }
}

/// Read-only guest facts that a per-instance process may publish to the
/// manager. The manager can display these facts without adopting the child's
/// ADB client, runtime session, or display bridge.
public struct RuntimeObservation: Codable, Equatable, Sendable {
    public var bootID: String = ""
    public var model: String = ""
    public var androidVersion: String = ""
    public var sdkVersion: String = ""
    public var rootUID: String = ""
    public var imei: String = ""
    public var renderer: String = ""
    public var screenSize: String = ""
    public init() {}
}

public enum OrbitError: LocalizedError, Sendable {
    case message(String)
    public var errorDescription: String? { switch self { case .message(let m): return m } }
}
