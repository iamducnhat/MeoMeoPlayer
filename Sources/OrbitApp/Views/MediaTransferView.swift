import AppKit
import SwiftUI
import UniformTypeIdentifiers
import EmulatorCore
import EmulatorPlatform

/// A bounded, session-fenced bridge for files that belong to the running
/// Android guest.  The view deliberately uses the private ADB client already
/// owned by AppModel; it never starts a second server or asks the user to
/// copy a shell command.
struct MediaRemoteFile: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let remotePath: String
    let byteCount: Int64?

    var fileKind: MediaTransferPath.FileKind {
        MediaTransferPath.fileKind(for: name)
    }

    var displaySize: String {
        guard let byteCount else { return "Size unavailable" }
        return ByteCountFormatter.orbit(byteCount)
    }

    init(id: UUID = UUID(), name: String, remotePath: String, byteCount: Int64? = nil) {
        self.id = id
        self.name = name
        self.remotePath = remotePath
        self.byteCount = byteCount
    }
}

/// Shared path rules are kept in a small value type so filename handling is
/// testable without an Android runtime.  Imported names are intentionally
/// conservative: Unicode letters and numbers survive, while separators,
/// control characters, shell punctuation, and traversal markers become `_`.
enum MediaTransferPath {
    static let guestRoot = "/sdcard/Download/MeoMeoPlayer"
    static let maximumFiles = 512
    static let maximumListingBytes = 512 * 1_024
    static let maximumFilenameScalars = 160

    enum FileKind: String, Equatable, Sendable {
        case image = "Image"
        case video = "Video"
        case other = "File"

        var icon: String {
            switch self {
            case .image: return "file-arrow-up"
            case .video: return "video-camera"
            case .other: return "file-arrow-up"
            }
        }
    }

    static func sanitizedFilename(_ source: String) -> String {
        let basename = String(source.split(separator: "/", omittingEmptySubsequences: false).last ?? "")
            .precomposedStringWithCanonicalMapping
        var result = String.UnicodeScalarView()
        result.reserveCapacity(min(basename.unicodeScalars.count, maximumFilenameScalars))

        var previousWasSeparator = false
        for scalar in basename.unicodeScalars {
            if result.count >= maximumFilenameScalars { break }
            let allowed = CharacterSet.alphanumerics.contains(scalar)
                || scalar == "." || scalar == "-" || scalar == "_"
            if allowed {
                result.append(scalar)
                previousWasSeparator = false
            } else if !previousWasSeparator {
                result.append("_")
                previousWasSeparator = true
            }
        }

        var value = String(result)
            .trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
        if value.isEmpty || value == "." || value == ".." { value = "file" }
        if value.hasPrefix(".") { value = "_" + value }
        return String(value.prefix(maximumFilenameScalars))
    }

    static func remotePath(for filename: String) -> String {
        "\(guestRoot)/\(filename)"
    }

    static func isDirectChild(_ path: String) -> Bool {
        guard path.hasPrefix(guestRoot + "/") else { return false }
        let name = String(path.dropFirst(guestRoot.count + 1))
        return !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\\")
            && !name.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" })
    }

    static func isMissingFolderListingError(_ error: ADBClientError) -> Bool {
        guard case .commandFailed(_, _, let stderr) = error else { return false }
        let lowercased = stderr.lowercased()
        return lowercased.contains("no such file or directory")
            && lowercased.contains(guestRoot.lowercased())
    }

    static func fileKind(for filename: String) -> FileKind {
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "bmp", "tif", "tiff", "avif":
            return .image
        case "mp4", "m4v", "mov", "webm", "mkv", "avi", "3gp", "mpeg", "mpg":
            return .video
        default:
            return .other
        }
    }
}

private struct MediaTransferFence: Equatable, Sendable {
    let epoch: UUID
    let bootID: String
}

private enum MediaTransferError: LocalizedError, Equatable, Sendable {
    case deviceNotRunning
    case missingBootID
    case listingLimit
    case invalidRemoteFile
    case staleSession
    case localDestinationExists
    case sharedFolderNotDirectory

    var errorDescription: String? {
        switch self {
        case .deviceNotRunning:
            return "Start the Android device before opening Files & Media."
        case .missingBootID:
            return "Android has not reported a boot identity yet. Wait for the device to finish starting, then try again."
        case .listingLimit:
            return "There are too many files in the MeoMeoPlayer media folder to display. Export or move some files, then refresh."
        case .invalidRemoteFile:
            return "That guest file is outside the MeoMeoPlayer media folder or has an unsupported path. Refresh and try again."
        case .staleSession:
            return "The Android session changed during the transfer. MeoMeoPlayer could not confirm completion. Try again."
        case .localDestinationExists:
            return "The selected destination already exists. Choose another name in the Save panel."
        case .sharedFolderNotDirectory:
            return "Choose a folder on this Mac for Files & Media."
        }
    }
}

private struct SharedFolderBookmarkRecord: Codable {
    var bookmarkData: Data?
    var path: String?
    var isEnabled: Bool
}

private final class ScopedSharedFolderAccess {
    let url: URL
    private var isAccessing: Bool

    init(url: URL, isAccessing: Bool) {
        self.url = url
        self.isAccessing = isAccessing
    }

    func stop() {
        guard isAccessing else { return }
        isAccessing = false
        url.stopAccessingSecurityScopedResource()
    }

    deinit { stop() }
}

@MainActor
final class MediaTransferController: ObservableObject {
    @Published private(set) var files: [MediaRemoteFile] = []
    @Published var selectedID: UUID?
    @Published private(set) var busy = false
    @Published private(set) var operationTitle = ""
    @Published private(set) var progress = 0
    @Published private(set) var total = 0
    @Published private(set) var status = ""
    @Published var error: String?
    @Published private(set) var permissionHint: String?
    @Published private(set) var sharedFolderEnabled = false
    @Published private(set) var sharedFolderPath: String?
    @Published private(set) var hasSharedFolderBookmark = false
    @Published private(set) var sharedFolderUnavailable = false

    var canCopyFromSharedFolder: Bool {
        sharedFolderEnabled && hasSharedFolderBookmark && !sharedFolderUnavailable
    }

    private weak var model: AppModel?
    private var deviceID: UUID?
    private var operation: Task<Void, Never>?

    deinit { operation?.cancel() }

    func configure(id: UUID, model: AppModel) {
        if deviceID != id {
            operation?.cancel()
            operation = nil
            files = []
            selectedID = nil
            status = ""
            error = nil
        }
        deviceID = id
        self.model = model
        refreshSharedFolderState()
    }

    func cancel() {
        operation?.cancel()
        operation = nil
        if busy { status = "Canceling…" }
    }

    func refresh() {
        guard !busy else { return }
        guard let id = deviceID, model?.phase(id) == .running else { return }
        busy = true
        operationTitle = "Reading guest files…"
        progress = 0
        total = 0
        error = nil
        permissionHint = nil
        operation = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                busy = false
                operation = nil
            }

            do {
                let (client, fence) = try await beginFence()
                let listed = try await listRemoteFiles(client: client)
                try Task.checkCancellation()
                try await verifyFence(fence, client: client)
                files = listed
                selectedID = selectedID.flatMap { selected in listed.contains(where: { $0.id == selected }) ? selected : nil }
                status = listed.isEmpty ? "The guest media folder is empty." : "\(listed.count) file\(listed.count == 1 ? "" : "s") available"
            } catch is CancellationError {
                status = "Refresh canceled"
            } catch {
                present(error)
            }
        }
    }

    func chooseAndImport() {
        guard !busy else { return }
        guard let id = deviceID, model?.phase(id) == .running else {
            present(MediaTransferError.deviceNotRunning)
            return
        }

        let folderAccess = acquireSharedFolderAccess()
        let panel = NSOpenPanel()
        panel.title = "Copy files to Android"
        panel.message = "Choose files to copy into the Android media folder."
        panel.prompt = "Copy to Android"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true
        panel.directoryURL = folderAccess?.url
        guard panel.runModal() == .OK, !panel.urls.isEmpty else {
            folderAccess?.stop()
            return
        }
        importFiles(panel.urls, retaining: folderAccess)
    }

    func importFiles(_ urls: [URL]) {
        importFiles(urls, retaining: nil)
    }

    private func importFiles(_ urls: [URL], retaining folderAccess: ScopedSharedFolderAccess?) {
        guard !busy, !urls.isEmpty else { return }
        guard let id = deviceID, let model, model.phase(id) == .running,
              let expectedEpoch = model.sessions[id]?.epoch,
              model.client(id) != nil else {
            folderAccess?.stop()
            present(MediaTransferError.deviceNotRunning)
            return
        }

        let sources = Array(urls.prefix(MediaTransferPath.maximumFiles))
        if sources.count < urls.count {
            folderAccess?.stop()
            present(MediaTransferError.listingLimit)
            return
        }

        // Reserve the one transfer slot before yielding to the task scheduler.
        // A dropped-file import can be followed immediately by the sheet's
        // on-appear refresh; that refresh must see this reservation.
        busy = true
        operationTitle = "Copying files to Android…"
        progress = 0
        total = sources.count
        error = nil
        permissionHint = nil
        operation = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                busy = false
                operation = nil
            }

            var scopedURLs: [URL] = []
            defer { scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }
            defer { folderAccess?.stop() }

            do {
                for source in sources {
                    try Task.checkCancellation()
                    guard source.isFileURL else { throw ADBClientError.invalidArgument(name: "import URL") }

                    // File-provider/drop URLs can require a security scope even
                    // for resource-value reads. Acquire it before inspecting the
                    // file and retain it until the entire transfer completes.
                    if source.startAccessingSecurityScopedResource() { scopedURLs.append(source) }
                    let resourceValues = try source.resourceValues(forKeys: [.isRegularFileKey])
                    guard resourceValues.isRegularFile == true else {
                        throw OrbitError.message("Choose regular files only: \(source.lastPathComponent)")
                    }
                }

                let (client, fence) = try await beginFence(expectedEpoch: expectedEpoch)
                _ = try await client.shell(["mkdir", "-p", MediaTransferPath.guestRoot], maxOutputBytes: 32 * 1_024)
                for source in sources {
                    try Task.checkCancellation()

                    let filename = MediaTransferPath.sanitizedFilename(source.lastPathComponent)
                    let remotePath = try await uniqueRemotePath(filename: filename, client: client)
                    operationTitle = "Copying \(source.lastPathComponent) to Android…"
                    _ = try await client.push(local: source, to: remotePath)
                    _ = try await client.shell([
                        "am", "broadcast", "-a", "android.intent.action.MEDIA_SCANNER_SCAN_FILE",
                        "-d", "file://\(remotePath)"
                    ], maxOutputBytes: 64 * 1_024)
                    try await verifyFence(fence, client: client)
                    progress += 1
                }
                let listed = try await listRemoteFiles(client: client)
                try await verifyFence(fence, client: client)
                files = listed
                status = "Imported \(progress) file\(progress == 1 ? "" : "s")"
            } catch is CancellationError {
                status = "Import canceled after \(progress) of \(total)"
            } catch {
                present(error)
            }
        }
    }

    func chooseAndExportSelected() {
        guard let selected = selectedFile else { return }
        guard !busy else { return }
        guard let id = deviceID, model?.phase(id) == .running else {
            present(MediaTransferError.deviceNotRunning)
            return
        }
        let folderAccess = acquireSharedFolderAccess()
        let panel = NSSavePanel()
        panel.title = "Copy \(selected.name) to this Mac"
        panel.message = "Choose where to save a copy from Android."
        panel.prompt = "Copy to Mac"
        panel.nameFieldStringValue = selected.name
        panel.canCreateDirectories = true
        panel.allowedContentTypes = UTType(filenameExtension: URL(fileURLWithPath: selected.name).pathExtension).map { [$0] } ?? [.data]
        panel.directoryURL = folderAccess?.url
        guard panel.runModal() == .OK, let url = panel.url else {
            folderAccess?.stop()
            return
        }
        export(selected, to: url, retaining: folderAccess)
    }

    func export(_ file: MediaRemoteFile, to destination: URL) {
        export(file, to: destination, retaining: nil)
    }

    private func export(_ file: MediaRemoteFile, to destination: URL, retaining folderAccess: ScopedSharedFolderAccess?) {
        guard !busy else { return }
        guard destination.isFileURL else {
            present(ADBClientError.invalidArgument(name: "export URL"))
            return
        }
        guard let id = deviceID, let model, model.phase(id) == .running else {
            present(MediaTransferError.deviceNotRunning)
            return
        }

        busy = true
        operationTitle = "Copying \(file.name) to this Mac…"
        progress = 0
        total = 1
        error = nil
        permissionHint = nil
        operation = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                busy = false
                operation = nil
            }
            defer { folderAccess?.stop() }

            let temporary = destination.deletingLastPathComponent()
                .appendingPathComponent(".\(destination.lastPathComponent).meomeoplayer-part-\(UUID().uuidString)")
            do {
                let (client, fence) = try await beginFence()
                guard MediaTransferPath.isDirectChild(file.remotePath) else { throw MediaTransferError.invalidRemoteFile }
                guard try await client.pathExists(file.remotePath) else { throw MediaTransferError.invalidRemoteFile }
                _ = try await client.pull(remotePath: file.remotePath, to: temporary)
                try Task.checkCancellation()
                try await verifyFence(fence, client: client)
                try moveExport(temporary, to: destination)
                do {
                    try await verifyFence(fence, client: client)
                } catch {
                    quarantine(destination)
                    throw MediaTransferError.staleSession
                }
                progress = 1
                status = "Copied \(file.name) to this Mac"
            } catch is CancellationError {
                removeTemporary(temporary)
                status = "Copy to Mac canceled"
            } catch {
                removeTemporary(temporary)
                present(error)
            }
        }
    }

    func handleSharedFolderSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let folder = urls.first else { return }
            chooseSharedFolder(folder)
        case .failure(let error):
            let value = error as NSError
            guard !(value.domain == NSCocoaErrorDomain && value.code == NSUserCancelledError) else { return }
            present(error)
        }
    }

    func retrySharedFolder() {
        guard sharedFolderEnabled else { return }
        guard let access = acquireSharedFolderAccess() else { return }
        access.stop()
        status = "Shared folder is ready"
    }

    func setSharedFolderEnabled(_ enabled: Bool) {
        guard !busy, sharedFolderEnabled != enabled else { return }
        let previous = sharedFolderEnabled
        sharedFolderEnabled = enabled
        do {
            try persistSharedFolderPreference()
            if enabled {
                refreshSharedFolderState()
            } else {
                sharedFolderUnavailable = false
                status = ""
            }
        } catch {
            sharedFolderEnabled = previous
            present(error)
        }
    }

    private func chooseSharedFolder(_ folder: URL) {
        guard folder.isFileURL else {
            present(ADBClientError.invalidArgument(name: "shared folder URL"))
            return
        }

        let access = ScopedSharedFolderAccess(
            url: folder,
            isAccessing: folder.startAccessingSecurityScopedResource()
        )
        defer { access.stop() }

        do {
            let values = try folder.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else { throw MediaTransferError.sharedFolderNotDirectory }
            try persistSharedFolderBookmark(for: folder)
            sharedFolderPath = folder.standardizedFileURL.path
            hasSharedFolderBookmark = true
            sharedFolderUnavailable = false
            status = "Shared folder selected"
            error = nil
        } catch {
            present(error)
        }
    }

    private func acquireSharedFolderAccess() -> ScopedSharedFolderAccess? {
        guard sharedFolderEnabled,
              let record = readSharedFolderPreference(),
              let bookmarkData = record.bookmarkData else {
            sharedFolderUnavailable = false
            return nil
        }

        hasSharedFolderBookmark = true
        sharedFolderPath = record.path
        do {
            let (folder, isStale) = try resolveSharedFolderBookmark(bookmarkData)
            let access = ScopedSharedFolderAccess(
                url: folder,
                isAccessing: folder.startAccessingSecurityScopedResource()
            )
            do {
                let values = try folder.resourceValues(forKeys: [.isDirectoryKey])
                guard values.isDirectory == true else { throw MediaTransferError.sharedFolderNotDirectory }
                if isStale { try persistSharedFolderBookmark(for: folder) }
                sharedFolderPath = folder.standardizedFileURL.path
                sharedFolderUnavailable = false
                return access
            } catch {
                access.stop()
                throw error
            }
        } catch {
            sharedFolderUnavailable = true
            return nil
        }
    }

    private func resolveSharedFolderBookmark(_ data: Data) throws -> (URL, Bool) {
        var isStale = false
        do {
            let folder = try URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope, .withoutUI, .withoutMounting],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            return (folder, isStale)
        } catch {
            isStale = false
            let folder = try URL(
                resolvingBookmarkData: data,
                options: [.withoutUI, .withoutMounting],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            return (folder, isStale)
        }
    }

    private func persistSharedFolderBookmark(for folder: URL) throws {
        let bookmarkData: Data
        do {
            bookmarkData = try folder.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            // This app is unsandboxed. Security-scoped bookmarks are retained
            // when the provider supports them; a regular bookmark remains a
            // useful path record on filesystems that do not.
            bookmarkData = try folder.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }

        let record = SharedFolderBookmarkRecord(
            bookmarkData: bookmarkData,
            path: folder.standardizedFileURL.path,
            isEnabled: sharedFolderEnabled
        )
        try writeSharedFolderPreference(record)
    }

    private func persistSharedFolderPreference() throws {
        let existing = readSharedFolderPreference()
        try writeSharedFolderPreference(SharedFolderBookmarkRecord(
            bookmarkData: existing?.bookmarkData,
            path: existing?.path,
            isEnabled: sharedFolderEnabled
        ))
    }

    private func readSharedFolderPreference() -> SharedFolderBookmarkRecord? {
        guard let url = sharedFolderBookmarkURL,
              let contents = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListDecoder().decode(SharedFolderBookmarkRecord.self, from: contents)
    }

    private func writeSharedFolderPreference(_ record: SharedFolderBookmarkRecord) throws {
        guard let bookmarkURL = sharedFolderBookmarkURL else {
            throw OrbitError.message("The shared folder preference could not be saved for this device.")
        }
        let directory = bookmarkURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let contents = try PropertyListEncoder().encode(record)
        try contents.write(to: bookmarkURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: bookmarkURL.path)
    }

    private func refreshSharedFolderState() {
        let record = readSharedFolderPreference()
        sharedFolderEnabled = record?.isEnabled ?? false
        hasSharedFolderBookmark = record?.bookmarkData != nil
        sharedFolderPath = record?.path
        sharedFolderUnavailable = false
        guard sharedFolderEnabled, hasSharedFolderBookmark,
              let access = acquireSharedFolderAccess() else { return }
        access.stop()
    }

    private var sharedFolderBookmarkURL: URL? {
        guard let deviceID, let model else { return nil }
        return model.store.baseURL
            .appendingPathComponent("SharedFolders", isDirectory: true)
            .appendingPathComponent("\(deviceID.uuidString).plist", isDirectory: false)
    }

    var selectedFile: MediaRemoteFile? {
        guard let selectedID else { return nil }
        return files.first { $0.id == selectedID }
    }

    private func beginFence(expectedEpoch: UUID? = nil) async throws -> (ADBClient, MediaTransferFence) {
        guard let id = deviceID, let model, model.phase(id) == .running, let session = model.sessions[id], let client = model.client(id) else {
            throw MediaTransferError.deviceNotRunning
        }
        guard expectedEpoch == nil || session.epoch == expectedEpoch else {
            throw MediaTransferError.staleSession
        }
        guard let expectedBootID = model.observations[id]?.bootID, !expectedBootID.isEmpty else {
            throw MediaTransferError.missingBootID
        }
        let liveBootID = try await client.bootID()
        guard liveBootID == expectedBootID else { throw MediaTransferError.staleSession }
        guard model.sessions[id]?.epoch == session.epoch,
              let currentClient = model.client(id), currentClient === client else {
            throw MediaTransferError.staleSession
        }
        return (client, MediaTransferFence(epoch: session.epoch, bootID: expectedBootID))
    }

    private func verifyFence(_ fence: MediaTransferFence, client: ADBClient) async throws {
        guard let id = deviceID, let model, model.phase(id) == .running,
              let session = model.sessions[id], session.epoch == fence.epoch,
              let currentClient = model.client(id), currentClient === client else {
            throw MediaTransferError.staleSession
        }
        let liveBootID = try await client.bootID()
        guard liveBootID == fence.bootID else { throw MediaTransferError.staleSession }
        guard let current = model.sessions[id], current.epoch == fence.epoch,
              let currentClient = model.client(id), currentClient === client else {
            throw MediaTransferError.staleSession
        }
    }

    private func uniqueRemotePath(filename: String, client: ADBClient) async throws -> String {
        let safe = MediaTransferPath.sanitizedFilename(filename)
        let parts = splitExtension(safe)
        for index in 1...10_000 {
            let candidateName: String
            if index == 1 {
                candidateName = safe
            } else {
                candidateName = "\(parts.stem) (\(index))\(parts.extensionSuffix)"
            }
            let candidate = MediaTransferPath.remotePath(for: candidateName)
            if try await client.pathExists(candidate) == false { return candidate }
        }
        throw MediaTransferError.listingLimit
    }

    private func splitExtension(_ filename: String) -> (stem: String, extensionSuffix: String) {
        let url = URL(fileURLWithPath: filename)
        let ext = url.pathExtension
        guard !ext.isEmpty else { return (filename, "") }
        let suffix = "." + ext
        let stem = String(filename.dropLast(suffix.count))
        return (stem.isEmpty ? "file" : stem, suffix)
    }

    private func listRemoteFiles(client: ADBClient) async throws -> [MediaRemoteFile] {
        // The folder is created lazily on the first import.  A fresh guest
        // therefore has a valid empty media state before any file has been
        // copied.  Check through this session's fenced ADB client instead of
        // turning `find: No such file or directory` into a user-facing error.
        guard try await client.pathExists(MediaTransferPath.guestRoot) else { return [] }

        let listing: String
        do {
            listing = try await client.shell([
                "find", MediaTransferPath.guestRoot, "-maxdepth", "1", "-type", "f", "-print"
            ], maxOutputBytes: MediaTransferPath.maximumListingBytes)
        } catch let error as ADBClientError {
            // The guest can remove the directory between `test -e` and
            // `find` (for example while storage is being mounted). Treat
            // only that specific missing-folder race as an empty state;
            // permission, transport, and other command failures remain
            // visible to the caller.
            if MediaTransferPath.isMissingFolderListingError(error) {
                return []
            }
            throw error
        }
        let paths = listing.split(whereSeparator: \.isNewline).map(String.init)
        guard paths.count <= MediaTransferPath.maximumFiles else { throw MediaTransferError.listingLimit }

        var result: [MediaRemoteFile] = []
        result.reserveCapacity(paths.count)
        for path in paths {
            guard MediaTransferPath.isDirectChild(path) else { continue }
            let name = String(path.dropFirst(MediaTransferPath.guestRoot.count + 1))
            guard name.unicodeScalars.count <= MediaTransferPath.maximumFilenameScalars else { continue }
            let byteCount = Int64((try? await client.shell(["stat", "-c", "%s", path], maxOutputBytes: 16 * 1_024))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            result.append(MediaRemoteFile(name: name, remotePath: path, byteCount: byteCount))
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func moveExport(_ temporary: URL, to destination: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: temporary.path) else { throw ADBClientError.invalidOutput }
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: temporary, backupItemName: nil, options: .usingNewMetadataOnly)
        } else {
            try fm.moveItem(at: temporary, to: destination)
        }
    }

    private func quarantine(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let quarantineURL = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).meomeoplayer-stale-\(UUID().uuidString)")
        try? FileManager.default.moveItem(at: url, to: quarantineURL)
    }

    private func removeTemporary(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private func present(_ error: Error) {
        self.error = error.localizedDescription
        let description = error.localizedDescription.lowercased()
        let wasADBPermissionError = (error as? ADBClientError).map { $0 == .permissionDenied } ?? false
        permissionHint = (wasADBPermissionError || description.contains("permission denied"))
            ? "Android denied access to the guest folder. Check the running device's storage policy or root controls, then refresh and try again."
            : nil
    }
}

struct MediaTransferView: View {
    let id: UUID
    @EnvironmentObject private var model: AppModel
    @ObservedObject var state: MediaTransferController
    @State private var isChoosingSharedFolder = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let error = state.error {
                ErrorBanner(message: error, dismiss: { state.error = nil })
            }
            if let permissionHint = state.permissionHint {
                SectionCaption(text: permissionHint)
            }
            sharedFolderControls
            if model.phase(id) != .running {
                EmptyState(symbol: "folder-open", title: "Start this device first", message: "You can choose a Mac folder now. Start Android to copy files between devices.")
            } else if state.files.isEmpty && !state.busy {
                EmptyState(symbol: "folder.open", title: "No guest files yet", message: "Import an image, video, or other file. MeoMeoPlayer stores files in a dedicated guest folder.")
            } else {
                fileList
            }
            footer
        }
        .padding(20)
        .frame(minWidth: 620, idealWidth: 760, minHeight: 460, idealHeight: 540)
        .onAppear {
            state.refresh()
        }
        .onDisappear { state.cancel() }
        .fileImporter(
            isPresented: $isChoosingSharedFolder,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false,
            onCompletion: { result in state.handleSharedFolderSelection(result) }
        )
        .navigationTitle("Files & Media")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            MeoIcon("folder.open", size: 24).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text("Files & Media").font(.title2.weight(.semibold))
                Text("Copy files between this Mac and Android.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button { state.refresh() } label: { MeoLabel("Refresh", icon: "arrow.clockwise") }
                .disabled(state.busy || model.phase(id) != .running)
        }
    }

    private var sharedFolderControls: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 12) {
                Toggle(
                    "Use Shared Folder",
                    isOn: Binding(
                        get: { state.sharedFolderEnabled },
                        set: { state.setSharedFolderEnabled($0) }
                    )
                )
                .disabled(state.busy)
                Spacer(minLength: 8)
                if state.sharedFolderEnabled {
                    Button {
                        isChoosingSharedFolder = true
                    } label: {
                        MeoLabel(state.hasSharedFolderBookmark ? "Change Folder…" : "Choose Folder…", icon: "folder.open")
                    }
                }
            }
            if state.sharedFolderEnabled {
                if state.sharedFolderUnavailable {
                    HStack(spacing: 10) {
                        Text(state.sharedFolderPath.map { "Unavailable · \($0)" } ?? "The saved Mac folder is unavailable.")
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                            .textSelection(.enabled)
                        Button("Try Again") { state.retrySharedFolder() }
                    }
                } else if let path = state.sharedFolderPath {
                    Text(path)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                } else {
                    Text("Choose a Mac folder for file copies.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                SectionCaption(text: "Files copy when you choose them. Android does not mount or sync this folder.")
            }
        }
    }

    private var fileList: some View {
        List(selection: $state.selectedID) {
            ForEach(state.files) { file in
                HStack(spacing: 10) {
                    MeoIcon(file.fileKind.icon, size: 18).foregroundStyle(.tint).frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.name).lineLimit(1).truncationMode(.middle)
                        Text("\(file.fileKind.rawValue) · \(file.displaySize)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
                .tag(file.id)
                .contextMenu {
                    Button("Copy to Mac…") { state.chooseAndExportSelected() }
                }
            }
        }
        .listStyle(.inset)
        .overlay {
            if state.busy && state.files.isEmpty {
                VStack(spacing: 9) {
                    ProgressView().controlSize(.small)
                    Text(state.operationTitle).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 9) {
            if state.busy {
                HStack(spacing: 8) {
                    ProgressView(value: Double(state.progress), total: Double(max(state.total, 1)))
                        .frame(width: 150)
                    Text(state.operationTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if state.total > 1 { Text("\(state.progress)/\(state.total)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary) }
                    Spacer()
                    Button("Cancel") { state.cancel() }
                }
            } else if !state.status.isEmpty {
                Text(state.status).font(.caption).foregroundStyle(.secondary)
            }

            HStack {
                Button { state.chooseAndImport() } label: {
                    MeoLabel(state.canCopyFromSharedFolder ? "Copy from Shared Folder…" : "Copy from Mac…", icon: "download-simple")
                }
                    .disabled(state.busy || model.phase(id) != .running)
                Spacer()
                Button { state.chooseAndExportSelected() } label: { MeoLabel("Copy to Mac…", icon: "file-arrow-up") }
                    .disabled(state.busy || state.selectedFile == nil || model.phase(id) != .running)
            }
            SectionCaption(text: "Files copied to Android go to /sdcard/Download/MeoMeoPlayer. Existing guest files stay in place; duplicate names receive a number.")
        }
    }
}

