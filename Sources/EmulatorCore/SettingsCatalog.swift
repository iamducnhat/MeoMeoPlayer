import Foundation

/// The value kinds understood by the generic Advanced settings view.
public enum SettingValueType: String, Codable, CaseIterable, Sendable {
    case boolean
    case integer
    case number
    case string
    case enumeration = "enum"
    case object
    case array
}

/// Whether a descriptor can be changed by the user in the current build.
public enum SettingMutability: String, Codable, CaseIterable, Sendable {
    case editable
    case readOnly
    case derived
}

/// The strongest application claim made by a catalog descriptor.
///
/// `configOnly` means that Orbit can carry the value in its configuration model,
/// but the current runtime does not claim to apply it to Android. `providerObservation`
/// is reserved for values obtained from the guest, Android SDK, ADB, or an external
/// provider. Keeping these states explicit prevents the Advanced view from presenting
/// a property spoof as an effective stock Android value.
public enum SettingApplicationCapability: String, Codable, CaseIterable, Sendable {
    case implemented
    case configOnly
    case unavailable
    case providerObservation
}

public struct SettingOption: Codable, Equatable, Sendable, Identifiable {
    public let value: JSONValue
    public let title: String

    public var id: String { value.displayValue + "|" + title }

    public init(value: JSONValue, title: String) {
        self.value = value
        self.title = title
    }
}

/// A numeric or logical range. Bounds and steps remain JSON values so a descriptor
/// can express constraints such as `host_memory_budget_mib` without inventing a
/// misleading fixed host limit.
public struct SettingRange: Codable, Equatable, Sendable {
    public let min: JSONValue?
    public let max: JSONValue?
    public let step: JSONValue?
    public let unit: String?

    public init(min: JSONValue? = nil, max: JSONValue? = nil, step: JSONValue? = nil, unit: String? = nil) {
        self.min = min
        self.max = max
        self.step = step
        self.unit = unit
    }
}

public struct SettingDescriptor: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let key: String
    public let group: String
    public let title: String
    public let description: String
    public let defaultValue: JSONValue
    public let options: [SettingOption]?
    public let range: SettingRange?
    public let mutability: SettingMutability
    public let valueType: SettingValueType
    public let applicationCapability: SettingApplicationCapability
    public let applyPhase: String
    public let implementationBasis: String
    public let editorEnabled: Bool
    public let notes: String?

    private enum CodingKeys: String, CodingKey {
        case id, key, group, title, description
        case defaultValue = "default"
        case options, range, mutability, valueType
        case applicationCapability, applyPhase, implementationBasis, editorEnabled, notes
    }

    public init(
        id: String,
        key: String,
        group: String,
        title: String,
        description: String,
        defaultValue: JSONValue,
        options: [SettingOption]? = nil,
        range: SettingRange? = nil,
        mutability: SettingMutability,
        valueType: SettingValueType,
        applicationCapability: SettingApplicationCapability,
        applyPhase: String,
        implementationBasis: String,
        editorEnabled: Bool = true,
        notes: String? = nil
    ) {
        self.id = id
        self.key = key
        self.group = group
        self.title = title
        self.description = description
        self.defaultValue = defaultValue
        self.options = options
        self.range = range
        self.mutability = mutability
        self.valueType = valueType
        self.applicationCapability = applicationCapability
        self.applyPhase = applyPhase
        self.implementationBasis = implementationBasis
        self.editorEnabled = editorEnabled
        self.notes = notes
    }
}

public struct CatalogGroup: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let key: String
    public let title: String
    public let description: String
    public let settings: [SettingDescriptor]

    public init(id: String, key: String, title: String, description: String, settings: [SettingDescriptor]) {
        self.id = id
        self.key = key
        self.title = title
        self.description = description
        self.settings = settings
    }
}

public struct SettingsCatalog: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let catalogVersion: String
    public let title: String
    public let groups: [CatalogGroup]

    public var settings: [SettingDescriptor] {
        groups.flatMap(\.settings)
    }

    public init(schemaVersion: Int = 1, catalogVersion: String, title: String, groups: [CatalogGroup]) {
        self.schemaVersion = schemaVersion
        self.catalogVersion = catalogVersion
        self.title = title
        self.groups = groups
    }

    public static func load(data: Data) throws -> SettingsCatalog {
        let decoder = JSONDecoder()
        return try decoder.decode(SettingsCatalog.self, from: data)
    }

    public static func load(from url: URL) throws -> SettingsCatalog {
        try load(data: Data(contentsOf: url))
    }

    public func setting(id: String) -> SettingDescriptor? {
        settings.first { $0.id == id }
    }

    public func setting(key: String) -> SettingDescriptor? {
        settings.first { $0.key == key }
    }
}
