import Foundation
#if canImport(Darwin)
import Darwin
#endif

public struct DeviceStoreMetadata: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var savedAt: Date
    public var deviceCount: Int
    public var documentID: UUID

    public init(
        schemaVersion: Int = 1,
        savedAt: Date = Date(),
        deviceCount: Int = 0,
        documentID: UUID = UUID()
    ) {
        self.schemaVersion = schemaVersion
        self.savedAt = savedAt
        self.deviceCount = deviceCount
        self.documentID = documentID
    }
}

public enum DeviceStoreError: Error, LocalizedError, Equatable, Sendable {
    case directoryCreationFailed(path: String, reason: String)
    case readFailed(path: String, reason: String)
    case writeFailed(path: String, reason: String)
    case corruptFile(path: String, preservedPath: String, reason: String)
    case duplicateDeviceID(UUID)
    case duplicateDeviceName(String)
    case deviceNotFound(UUID)
    case cloneSourceChanged(UUID)
    case deleteFailed(path: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case let .directoryCreationFailed(path, reason):
            return "Could not create MeoMeoPlayer device directory at \(path): \(reason)"
        case let .readFailed(path, reason):
            return "Could not read MeoMeoPlayer device store at \(path): \(reason)"
        case let .writeFailed(path, reason):
            return "Could not write MeoMeoPlayer device store at \(path): \(reason)"
        case let .corruptFile(path, preservedPath, reason):
            return "MeoMeoPlayer device store is corrupt at \(path). The original was preserved at \(preservedPath): \(reason)"
        case let .duplicateDeviceID(id):
            return "The device list contains duplicate ID \(id.uuidString)."
        case let .duplicateDeviceName(name):
            return "A device named \(name) already exists. Choose a different name for the clone."
        case let .deviceNotFound(id):
            return "No device with ID \(id.uuidString) exists in the MeoMeoPlayer store."
        case let .cloneSourceChanged(id):
            return "Device \(id.uuidString) changed while it was being cloned. No clone was added. Try again."
        case let .deleteFailed(path, reason):
            return "Could not delete MeoMeoPlayer device data at \(path): \(reason)"
        }
    }
}

public struct DeviceStore {
    public static let storeFileName = "devices.json"
    public static let devicesDirectoryName = "devices"

    public let baseURL: URL

    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    /// `flock` is process scoped on some Darwin filesystems.  Keep a
    /// recursive in-process guard as well so two AppModels in one process,
    /// or a future transaction that calls another store helper, cannot wait
    /// on itself while the UI actor is holding the file descriptor.
    private static let processLock = NSRecursiveLock()

    private struct Document: Codable {
        var metadata: DeviceStoreMetadata
        var devices: [DeviceInstance]
    }

    public init(baseURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.baseURL = baseURL ?? Self.defaultBaseURL(fileManager: fileManager)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    /// Loads every device from the single store document.  A missing store is
    /// an empty store.  Decode failures preserve the bytes before returning a
    /// clear error; no automatic overwrite is attempted.
    public func load() throws -> [DeviceInstance] {
        let url = storeURL
        guard fileManager.fileExists(atPath: url.path) else { return [] }

        let data: Data
        do {
            data = try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch {
            throw DeviceStoreError.readFailed(path: url.path, reason: error.localizedDescription)
        }

        do {
            return try decodeDocument(data).devices
        } catch {
            let preservedURL = preserveCorruptFile(at: url)
            throw DeviceStoreError.corruptFile(
                path: url.path,
                preservedPath: preservedURL.path,
                reason: error.localizedDescription
            )
        }
    }

    /// Reads the metadata stored with the device list.  A legacy bare array
    /// gets useful derived metadata rather than failing solely because it has
    /// no envelope.
    public func metadata() throws -> DeviceStoreMetadata {
        let url = storeURL
        guard fileManager.fileExists(atPath: url.path) else {
            return DeviceStoreMetadata()
        }

        let data: Data
        do {
            data = try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch {
            throw DeviceStoreError.readFailed(path: url.path, reason: error.localizedDescription)
        }

        do {
            return try decodeDocument(data).metadata
        } catch {
            let preservedURL = preserveCorruptFile(at: url)
            throw DeviceStoreError.corruptFile(
                path: url.path,
                preservedPath: preservedURL.path,
                reason: error.localizedDescription
            )
        }
    }

    /// Persists the entire list as one versioned document.  The temporary
    /// file is created beside the destination and then moved/replaced so an
    /// interrupted write cannot leave a half-written JSON document.
    public func save(_ devices: [DeviceInstance]) throws {
        var seen = Set<UUID>()
        for device in devices {
            if seen.insert(device.id).inserted == false {
                throw DeviceStoreError.duplicateDeviceID(device.id)
            }
        }

        try withStoreLock {
            try saveUnlocked(devices)
        }
    }

    /// Inserts one device into the latest on-disk document while holding the
    /// store lock. Callers must use this for user-created devices instead of
    /// appending to a locally loaded list and saving a stale full snapshot.
    @discardableResult
    public func insert(_ device: DeviceInstance) throws -> DeviceInstance {
        try withStoreLock {
            var devices = try load()
            guard !devices.contains(where: { $0.id == device.id }) else {
                throw DeviceStoreError.duplicateDeviceID(device.id)
            }
            devices.append(device)
            try validateUniqueIDs(devices)
            try saveUnlocked(devices)
            return device
        }
    }

    /// Updates one device against the latest on-disk document while holding
    /// the cross-process store lock.  Instance apps use this for settings and
    /// last-opened timestamps so a child never writes a stale manager copy of
    /// the entire library over another device's changes.
    @discardableResult
    public func update(_ id: UUID, _ mutate: (inout DeviceInstance) throws -> Void) throws -> DeviceInstance {
        try withStoreLock {
            var devices = try load()
            guard let index = devices.firstIndex(where: { $0.id == id }) else {
                throw DeviceStoreError.deviceNotFound(id)
            }
            try mutate(&devices[index])
            try validateUniqueIDs(devices)
            try saveUnlocked(devices)
            return devices[index]
        }
    }

    /// Captures the canonical device record and creates clone metadata without
    /// publishing it. The expensive AVD disk copy is performed by the
    /// platform layer after this short catalog read, so unrelated library
    /// edits remain available while a large guest is copied.
    public func stoppedCloneSnapshot(
        sourceID: UUID,
        name: String
    ) throws -> (source: DeviceInstance, clone: DeviceInstance) {
        try withStoreLock {
            let devices = try load()
            guard let source = devices.first(where: { $0.id == sourceID }) else {
                throw DeviceStoreError.deviceNotFound(sourceID)
            }
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else {
                throw DeviceStoreError.writeFailed(path: storeURL.path, reason: "A clone name cannot be empty.")
            }
            guard !devices.contains(where: { $0.name.localizedCaseInsensitiveCompare(trimmedName) == .orderedSame }) else {
                throw DeviceStoreError.duplicateDeviceName(trimmedName)
            }

            var clone = source
            clone.id = UUID()
            clone.name = trimmedName
            clone.createdAt = Date()
            clone.lastOpenedAt = nil
            clone.isFavorite = false
            clone.avdName = Self.generatedAVDName(for: clone.id)
            // Keep the saved device identity with the copied Android userdata.
            // The emulator assigns the clone a new host UUID and AVD path;
            // guest-visible identity continues from the copied data.
            return (source, clone)
        }
    }

    /// Publishes a prepared clone in a short catalog transaction. The source
    /// record must still match the snapshot taken before the disk copy, which
    /// prevents a concurrent rename/configuration edit or deletion from
    /// producing a clone whose host settings disagree with its guest data.
    @discardableResult
    public func publishStoppedClone(
        _ clone: DeviceInstance,
        source expectedSource: DeviceInstance
    ) throws -> DeviceInstance {
        try withStoreLock {
            var devices = try load()
            guard let source = devices.first(where: { $0.id == expectedSource.id }), source == expectedSource else {
                throw DeviceStoreError.cloneSourceChanged(expectedSource.id)
            }
            guard !devices.contains(where: { $0.id == clone.id }) else {
                throw DeviceStoreError.duplicateDeviceID(clone.id)
            }
            guard !devices.contains(where: { $0.name.localizedCaseInsensitiveCompare(clone.name) == .orderedSame }) else {
                throw DeviceStoreError.duplicateDeviceName(clone.name)
            }
            guard clone.avdName == Self.generatedAVDName(for: clone.id) else {
                throw DeviceStoreError.writeFailed(path: storeURL.path, reason: "The clone AVD name does not match its new device identity.")
            }
            devices.append(clone)
            try validateUniqueIDs(devices)
            try saveUnlocked(devices)
            return clone
        }
    }

    /// Returns the private directory owned by this store for a device ID.  It
    /// does not create or remove anything and never accepts a caller-provided
    /// path, which keeps delete/clone operations scoped to this store.
    public func directory(for id: UUID) -> URL {
        baseURL
            .appendingPathComponent(Self.devicesDirectoryName, isDirectory: true)
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    }

    /// Clones a device into this store and gives the clone a fresh identity,
    /// UUID and AVD directory.  The source must already belong to the store.
    @discardableResult
    public func cloneNewIdentity(_ device: DeviceInstance, imagePackage: String? = nil) throws -> DeviceInstance {
        try withStoreLock {
            var devices = try load()
            guard let source = devices.first(where: { $0.id == device.id }) else {
                throw DeviceStoreError.deviceNotFound(device.id)
            }

            var clone = source
            if let imagePackage { clone.configuration.imagePackage = imagePackage }
            clone.id = UUID()
            clone.createdAt = Date()
            clone.lastOpenedAt = nil
            clone.isFavorite = false
            clone.avdName = "orbit_" + clone.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            clone.name = uniqueCloneName(from: source.name, existing: devices)

            let preset = DevicePreset.preset(id: source.identity.presetID)
                ?? DevicePreset.preset(id: source.configuration.devicePreset)
                ?? DevicePreset(
                    id: source.configuration.devicePreset,
                    name: source.identity.marketingName,
                    brand: source.identity.brand,
                    model: source.identity.model,
                    avdPreset: source.configuration.devicePreset
                )
            clone.identity = DeviceIdentity.generated(preset: preset)
            if source.identity.isCustom {
                clone.identity.isCustom = true
                clone.identity.brand = source.identity.brand
                clone.identity.manufacturer = source.identity.manufacturer
                clone.identity.marketingName = source.identity.marketingName
                clone.identity.model = source.identity.model
            }
            clone.identity.epoch = max(1, source.identity.epoch + 1)

            devices.append(clone)
            try validateUniqueIDs(devices)
            try saveUnlocked(devices)
            return clone
        }
    }

    /// Rotates the identity of an existing device while preserving its UUID,
    /// configuration and name.  This is useful for an explicit reset action;
    /// it does not claim a hardware-backed or Google-trusted identity.
    @discardableResult
    public func resetIdentity(_ device: DeviceInstance) throws -> DeviceInstance {
        try withStoreLock {
            var devices = try load()
            guard let index = devices.firstIndex(where: { $0.id == device.id }) else {
                throw DeviceStoreError.deviceNotFound(device.id)
            }

            var replacement = devices[index]
            let preset = DevicePreset.preset(id: replacement.identity.presetID)
                ?? DevicePreset.preset(id: replacement.configuration.devicePreset)
                ?? DevicePreset.pixel5
            replacement.identity = DeviceIdentity.generated(preset: preset)
            replacement.identity.epoch = max(1, devices[index].identity.epoch + 1)
            replacement.lastOpenedAt = nil
            devices[index] = replacement
            try validateUniqueIDs(devices)
            try saveUnlocked(devices)
            return replacement
        }
    }

    /// Deletes only the matching record and its derived per-device directory
    /// under this store's own base URL.
    public func delete(_ id: UUID) throws {
        try withStoreLock {
            var devices = try load()
            guard devices.contains(where: { $0.id == id }) else {
                throw DeviceStoreError.deviceNotFound(id)
            }
            devices.removeAll { $0.id == id }
            try validateUniqueIDs(devices)
            try saveUnlocked(devices)

            let deviceDirectory = directory(for: id)
            guard fileManager.fileExists(atPath: deviceDirectory.path) else { return }
            do {
                try fileManager.removeItem(at: deviceDirectory)
            } catch {
                throw DeviceStoreError.deleteFailed(path: deviceDirectory.path, reason: error.localizedDescription)
            }
        }
    }

    private var storeURL: URL {
        baseURL.appendingPathComponent(Self.storeFileName, isDirectory: false)
    }

    private var lockURL: URL {
        baseURL.appendingPathComponent("devices.lock", isDirectory: false)
    }

    private func withStoreLock<T>(_ body: () throws -> T) throws -> T {
        Self.processLock.lock()
        defer { Self.processLock.unlock() }
        try ensureDirectories()
        #if canImport(Darwin)
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw DeviceStoreError.writeFailed(path: lockURL.path, reason: "Could not open the device store lock.")
        }
        let deadline = Date().addingTimeInterval(2)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let lockError = errno
            guard lockError == EWOULDBLOCK || lockError == EAGAIN,
                  Date() < deadline else {
                close(descriptor)
                throw DeviceStoreError.writeFailed(path: lockURL.path, reason: "Could not acquire the device store lock within 2 seconds.")
            }
            usleep(10_000)
        }
        defer {
            _ = flock(descriptor, LOCK_UN)
            close(descriptor)
        }
        return try body()
        #else
        return try body()
        #endif
    }

    private func saveUnlocked(_ devices: [DeviceInstance]) throws {
        try ensureDirectories()
        let document = Document(
            metadata: DeviceStoreMetadata(deviceCount: devices.count),
            devices: devices
        )
        let data: Data
        do {
            data = try encoder.encode(document)
        } catch {
            throw DeviceStoreError.writeFailed(path: storeURL.path, reason: error.localizedDescription)
        }
        try atomicWrite(data, to: storeURL)
    }

    private func validateUniqueIDs(_ devices: [DeviceInstance]) throws {
        var seen = Set<UUID>()
        for device in devices where !seen.insert(device.id).inserted {
            throw DeviceStoreError.duplicateDeviceID(device.id)
        }
    }

    private static func defaultBaseURL(fileManager: FileManager) -> URL {
        let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let current = applicationSupport.appendingPathComponent("MeoMeoPlayer", isDirectory: true)
        let legacy = applicationSupport.appendingPathComponent("Orbit", isDirectory: true)
        if !fileManager.fileExists(atPath: current.appendingPathComponent(storeFileName).path),
           fileManager.fileExists(atPath: legacy.appendingPathComponent(storeFileName).path) {
            return legacy
        }
        return current
    }

    private func ensureDirectories() throws {
        do {
            try fileManager.createDirectory(at: baseURL, withIntermediateDirectories: true)
            try fileManager.createDirectory(
                at: baseURL.appendingPathComponent(Self.devicesDirectoryName, isDirectory: true),
                withIntermediateDirectories: true
            )
        } catch {
            throw DeviceStoreError.directoryCreationFailed(path: baseURL.path, reason: error.localizedDescription)
        }
    }

    private func decodeDocument(_ data: Data) throws -> Document {
        if let document = try? decoder.decode(Document.self, from: data) {
            return document
        }
        let devices = try decoder.decode([DeviceInstance].self, from: data)
        return Document(metadata: DeviceStoreMetadata(deviceCount: devices.count), devices: devices)
    }

    private func atomicWrite(_ data: Data, to destination: URL) throws {
        let temporary = destination
            .deletingPathExtension()
            .appendingPathExtension("atomic-\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary, options: [.atomic])
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try fileManager.moveItem(at: temporary, to: destination)
            }
        } catch {
            if fileManager.fileExists(atPath: temporary.path) {
                try? fileManager.removeItem(at: temporary)
            }
            throw DeviceStoreError.writeFailed(path: destination.path, reason: error.localizedDescription)
        }
    }

    private func preserveCorruptFile(at url: URL) -> URL {
        let preserved = url
            .deletingPathExtension()
            .appendingPathExtension("corrupt-\(UUID().uuidString).json")
        do {
            try fileManager.copyItem(at: url, to: preserved)
            return preserved
        } catch {
            // The original remains untouched, so returning it still accurately
            // identifies the preserved bytes when the copy cannot be made.
            return url
        }
    }

    private func uniqueCloneName(from name: String, existing: [DeviceInstance]) -> String {
        let base = name.isEmpty ? "Android Device" : name
        var candidate = base + " Copy"
        var suffix = 2
        let names = Set(existing.map(\.name))
        while names.contains(candidate) {
            candidate = "\(base) Copy \(suffix)"
            suffix += 1
        }
        return candidate
    }

    private static func generatedAVDName(for id: UUID) -> String {
        "orbit_" + id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}
