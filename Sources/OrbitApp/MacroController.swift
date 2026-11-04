import AppKit
import Combine
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import EmulatorCore
import EmulatorPlatform

/// A persisted macro document. The source remains editable so importing and
/// exporting never turns the macro into an opaque binary format.
struct MacroDocument: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var source: String
    var updatedAt: Date

    init(id: UUID = UUID(), name: String = "New Macro", source: String, updatedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.source = source
        self.updatedAt = updatedAt
    }
}

/// Main-actor fence owned by one macro playback session. Stop invalidates it
/// synchronously before releasing any guest inputs; queued actor work then
/// fails its next sink check instead of acquiring a new contact after Stop.
@MainActor
final class MacroPlaybackGenerationFence {
    private(set) var generation: UInt64 = 0
    private(set) var invalidated = false

    func invalidate() {
        generation &+= 1
        invalidated = true
    }

    func accepts(_ token: UInt64) -> Bool {
        !invalidated && token == generation
    }
}

/// Owns the controller-side identity of one playback run.  A cancelled task
/// can finish after Stop has already started a replacement run; the old task
/// may still clean up its own sink, but it must not clear the replacement's
/// controller state.
@MainActor
final class MacroPlaybackRunLease {
    private(set) var currentID: UUID?

    @discardableResult
    func begin() -> UUID {
        let id = UUID()
        currentID = id
        return id
    }

    func isCurrent(_ id: UUID) -> Bool {
        currentID == id
    }

    @discardableResult
    func finishIfCurrent(_ id: UUID) -> Bool {
        guard currentID == id else { return false }
        currentID = nil
        return true
    }

    func invalidate(_ id: UUID? = nil) {
        guard id == nil || id == currentID else { return }
        currentID = nil
    }
}

/// Main-actor orchestration for the macro editor. Runtime input is sent only
/// through the current DisplayBridge/ADBClient pair captured at `run()` time;
/// a replaced epoch or bridge invalidates every subsequent command.
@MainActor
final class MacroController: ObservableObject {
    @Published var documents: [MacroDocument] = []
    @Published var selectedID: UUID?
    @Published var draftName = "New Macro"
    @Published var draftSource = "-- Add commands here\ntap at 0.5, 0.5\n"
    @Published var status = ""
    @Published var error: String?
    @Published var isPlaying = false
    @Published var isRecording = false
    @Published var repeatCount = 1
    @Published var intervalSeconds: Double = 0

    private weak var model: AppModel?
    private let deviceID: UUID
    /// Tests and recovery tooling can point a controller at an isolated store.
    /// The normal app path remains AppModel's DeviceStore base URL.
    private let storageBaseURL: URL?
    private var modelSubscriptions = Set<AnyCancellable>()
    private var playback: MacroPlaybackController?
    private var playbackTask: Task<Void, Never>?
    private var playbackSink: MacroExecutionSinkAdapter?
    private let playbackRunLease = MacroPlaybackRunLease()
    /// An unresolved local input release blocks another macro in the same
    /// runtime epoch.  A new Android session gets a fresh input state and
    /// clears this gate through `handleRuntimeChange`.
    private var cleanupBlockedEpoch: UUID?

    private weak var recordingBridge: DisplayBridge?
    private var recordingPresentationObserverToken: UUID?
    private var recordingEpoch: UUID?
    private var recordingGeneration: UInt64?
    private var recordingEvents: [MacroEvent] = []
    private var lastRecordedAt: Date?

    init(deviceID: UUID, model: AppModel, storageBaseURL: URL? = nil) {
        self.deviceID = deviceID
        self.model = model
        self.storageBaseURL = storageBaseURL
        loadDocuments()
        observeRuntime(model)
        if let first = documents.first {
            selectedID = first.id
            loadDraft(from: first)
        }
    }

    /// Isolated-store initializer used by persistence checks. Runtime
    /// playback remains unavailable without an AppModel, while document
    /// editing and filesystem transactions can be tested without starting the
    /// Android runtime or touching the user's device library.
    init(deviceID: UUID, storageBaseURL: URL) {
        self.deviceID = deviceID
        self.model = nil
        self.storageBaseURL = storageBaseURL
        loadDocuments()
        if let first = documents.first {
            selectedID = first.id
            loadDraft(from: first)
        }
    }

    private func observeRuntime(_ model: AppModel) {
        model.$sessions
            .combineLatest(model.$phases, model.$bridges)
            .receive(on: RunLoop.main)
            .sink { @MainActor [weak self] sessions, phases, bridges in
                self?.handleRuntimeChange(sessions: sessions, phases: phases, bridges: bridges)
            }
            .store(in: &modelSubscriptions)
    }

    private func handleRuntimeChange(
        sessions: [UUID: RuntimeSession],
        phases: [UUID: DevicePhase],
        bridges: [UUID: DisplayBridge]
    ) {
        let session = sessions[deviceID]
        let phase = phases[deviceID] ?? .stopped
        let bridge = bridges[deviceID]

        if let blockedEpoch = cleanupBlockedEpoch, session?.epoch != blockedEpoch {
            cleanupBlockedEpoch = nil
        }

        if isRecording {
            let recordingStillTargetsCurrentSession =
                session?.epoch == recordingEpoch
                && phase == .running
                && recordingBridge === bridge
                && recordingGeneration == bridge?.sessionGeneration
            if !recordingStillTargetsCurrentSession {
                stopRecording()
                error = "Recording stopped because the Android session changed."
                status = ""
            }
        }

        if isPlaying, let sink = playbackSink, !sink.isSessionStillValid() {
            stop()
            if cleanupBlockedEpoch != sink.expectedEpoch {
                error = "Macro playback stopped because the Android session changed."
                status = ""
            }
        }
    }

    func select(_ id: UUID) {
        guard !isPlaying, let document = documents.first(where: { $0.id == id }) else { return }
        selectedID = id
        loadDraft(from: document)
        error = nil
        status = ""
    }

    func newMacro() {
        guard !isPlaying else { return }
        if isRecording { stopRecording() }
        let document = MacroDocument(
            name: "New Macro",
            source: "-- A MeoMeoPlayer macro\ntap at 0.5, 0.5\n"
        )
        do {
            try persist(document)
        } catch {
            self.error = persistenceErrorMessage(error)
            status = ""
            return
        }
        documents.append(document)
        documents.sort { $0.updatedAt > $1.updatedAt }
        selectedID = document.id
        loadDraft(from: document)
        status = "New macro created."
        error = nil
    }

    @discardableResult
    func validate() -> Bool {
        do {
            let script = try MacroScript.parse(draftSource)
            status = "Ready · \(expandedCommandCount(script.commands)) command\(expandedCommandCount(script.commands) == 1 ? "" : "s")"
            error = nil
            return true
        } catch let thrownError {
            self.error = localized(thrownError)
            status = ""
            return false
        }
    }

    func save() {
        do {
            _ = try MacroScript.parse(draftSource)
            let name = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                throw MacroScriptError.invalidValue(line: nil, column: nil, field: "macro name", message: "must not be empty")
            }
            let id = selectedID ?? UUID()
            let document = MacroDocument(id: id, name: name, source: draftSource, updatedAt: Date())
            do {
                try persist(document)
            } catch {
                self.error = persistenceErrorMessage(error)
                status = ""
                return
            }
            if let index = documents.firstIndex(where: { $0.id == id }) {
                documents[index] = document
            } else {
                documents.append(document)
            }
            documents.sort { $0.updatedAt > $1.updatedAt }
            selectedID = id
            error = nil
            status = "Saved \(name)."
        } catch let thrownError {
            self.error = localized(thrownError)
            status = ""
        }
    }

    func run() {
        guard !isPlaying else { return }
        guard !isRecording else {
            error = "Stop recording before running a macro."
            return
        }
        guard let model,
              model.phase(deviceID) == .running,
              let session = model.sessions[deviceID],
              let bridge = model.bridges[deviceID],
              let client = model.client(deviceID)
        else {
            error = "Start the Android device before running a macro."
            status = ""
            return
        }
        if cleanupBlockedEpoch == session.epoch {
            error = "Android may still have touches or keys held down. Restart Android before running another macro."
            status = ""
            return
        }
        cleanupBlockedEpoch = nil
        guard intervalSeconds.isFinite, intervalSeconds >= 0, intervalSeconds <= MacroLimits.default.maximumDuration else {
            error = "Interval must be between 0 and \(MacroLimits.default.maximumDuration) seconds."
            status = ""
            return
        }
        let script: MacroScript
        do {
            script = try MacroScript.parse(draftSource)
        } catch let thrownError {
            self.error = localized(thrownError)
            status = ""
            return
        }

        let runID = playbackRunLease.begin()

        let fence = MacroSessionFence(id: session.epoch)
        let playbackGenerationFence = MacroPlaybackGenerationFence()
        let sink = MacroExecutionSinkAdapter(
            model: model,
            deviceID: deviceID,
            expectedEpoch: session.epoch,
            bridge: bridge,
            client: client,
            contactCoordinator: model.inputCoordinator(deviceID),
            playbackGenerationFence: playbackGenerationFence
        )
        sink.installPresentationChangeObserver()
        let clock = MacroSessionAwareClock(sink: sink, fence: fence)
        let playback = MacroPlaybackController(sink: sink, clock: clock)
        self.playback = playback
        self.playbackSink = sink
        self.isPlaying = true
        self.error = nil
        self.status = repeatCount > 1 ? "Running · 1 of \(repeatCount)…" : "Running…"

        let iterations = max(1, min(1_000, repeatCount))
        let interval = intervalSeconds
        playbackTask = Task { @MainActor [weak self] in
            do {
                for iteration in 0..<iterations {
                    _ = try await playback.play(script, session: fence)
                    guard iteration + 1 < iterations else { break }
                    guard await sink.isSessionValid(fence) else { throw MacroScriptError.staleSession }
                    if interval > 0 { try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000)) }
                    guard await sink.isSessionValid(fence) else { throw MacroScriptError.staleSession }
                    // A stop followed immediately by a new run can leave the
                    // old task alive until its next suspension point.  Never
                    // let that stale task publish status into the replacement
                    // run.
                    guard let self,
                          self.playbackRunLease.isCurrent(runID),
                          self.playbackSink === sink else { return }
                    self.status = "Running · \(iteration + 2) of \(iterations)…"
                }
                sink.invalidateBeforeRelease()
                let cleanup = sink.releaseActiveInputsIfSessionValid()
                sink.removePresentationChangeObserver()
                // Finish the sink's cleanup even if the controller has been
                // deallocated.  If another run replaced this sink, its state
                // belongs to that run and must remain untouched.
                guard let self,
                      self.playbackRunLease.isCurrent(runID),
                      self.playbackSink === sink else { return }
                self.playbackRunLease.finishIfCurrent(runID)
                self.isPlaying = false
                self.playback = nil
                self.playbackSink = nil
                self.playbackTask = nil
                if cleanup.requiresRecovery {
                    self.cleanupBlockedEpoch = sink.expectedEpoch
                    self.error = cleanup.userMessage
                    self.status = "Stopped · Android input may still be held."
                    return
                }
                self.error = nil
                self.status = "Completed."
            } catch {
                sink.invalidateBeforeRelease()
                let cleanup = sink.releaseActiveInputsIfSessionValid()
                sink.removePresentationChangeObserver()
                // See the completion path above: cleanup is owned by this
                // sink, while controller bookkeeping is conditional on this
                // still being the current run.
                guard let self,
                      self.playbackRunLease.isCurrent(runID),
                      self.playbackSink === sink else { return }
                self.playbackRunLease.finishIfCurrent(runID)
                self.isPlaying = false
                self.playback = nil
                self.playbackSink = nil
                self.playbackTask = nil
                if cleanup.requiresRecovery {
                    self.cleanupBlockedEpoch = sink.expectedEpoch
                    self.error = "\(self.localized(error)) \(cleanup.userMessage)"
                    self.status = "Stopped · Android input may still be held."
                } else {
                    self.error = self.localized(error)
                    self.status = ""
                }
            }
        }
    }

    func stop() {
        guard isPlaying || playback != nil else { return }
        let currentPlayback = playback
        // This is deliberately synchronous on MainActor. The actor cancel
        // message below may be queued behind a command that is already
        // awaiting the sink, so the sink fence must close first.
        let sink = playbackSink
        playbackRunLease.invalidate()
        sink?.invalidateBeforeRelease()
        playbackTask?.cancel()
        playbackTask = nil
        isPlaying = false
        playback = nil
        let cleanup = sink?.releaseActiveInputsIfSessionValid()
        sink?.removePresentationChangeObserver()
        if let sink, let cleanup, cleanup.requiresRecovery {
            cleanupBlockedEpoch = sink.expectedEpoch
            error = cleanup.userMessage
            status = "Stopped · Android input may still be held."
        } else {
            status = "Stopped."
        }
        playbackSink = nil
        Task { await currentPlayback?.cancel() }
    }

    func startRecording() {
        guard !isPlaying, !isRecording else { return }
        guard let model,
              model.phase(deviceID) == .running,
              let session = model.sessions[deviceID],
              let bridge = model.bridges[deviceID]
        else {
            error = "Start the Android device before recording input."
            return
        }
        recordingBridge?.inputObserver = nil
        recordingBridge?.logicalInputObserver = nil
        recordingBridge = bridge
        recordingPresentationObserverToken = bridge.addGuestDisplayPresentationChangeObserver { [weak self] _, _ in
            guard let self, self.isRecording else { return }
            self.stopRecording()
            self.error = "Recording stopped because Android display orientation changed."
            self.status = ""
        }
        recordingEpoch = session.epoch
        recordingGeneration = bridge.sessionGeneration
        recordingEvents = []
        lastRecordedAt = nil
        isRecording = true
        error = nil
        status = "Recording input…"
        bridge.inputObserver = { [weak self] observation in
            // Touches and wheels are recorded from the logical stream below;
            // the compatibility observer remains the source for key/text
            // events and must not duplicate physical coordinates.
            switch observation.payload {
            case .touch, .scroll:
                return
            case .key, .systemKey, .text:
                self?.record(observation)
            }
        }
        bridge.logicalInputObserver = { [weak self] observation in
            switch observation.payload {
            case .touch, .scroll:
                self?.record(observation)
            case .key, .systemKey, .text:
                return
            }
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        let bridge = recordingBridge
        bridge?.inputObserver = nil
        bridge?.logicalInputObserver = nil
        if let token = recordingPresentationObserverToken {
            bridge?.removeGuestDisplayPresentationChangeObserver(token)
            recordingPresentationObserverToken = nil
        }
        recordingBridge = nil
        recordingEpoch = nil
        recordingGeneration = nil
        isRecording = false
        let events = recordingEvents
        recordingEvents = []
        lastRecordedAt = nil
        if events.isEmpty {
            status = "No input events recorded."
            return
        }
        draftSource = MacroRecorder.source(for: events)
        status = "Recorded \(events.count) input event\(events.count == 1 ? "" : "s"). Save to keep it."
        error = nil
    }

    func importMacro() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType.json, .plainText, .data]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a MeoMeoPlayer macro source or JSON document."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            let imported: MacroDocument
            if url.pathExtension.lowercased() == "json" || url.pathExtension.lowercased() == "meomacro" {
                if let decoded = try? Self.decoder.decode(MacroDocument.self, from: data) {
                    imported = MacroDocument(name: decoded.name, source: decoded.source)
                } else {
                    throw MacroScriptError.invalidSyntax(line: nil, column: nil, message: "JSON macro document is missing name or source")
                }
            } else {
                guard let source = String(data: data, encoding: .utf8) else {
                    throw MacroScriptError.invalidSyntax(line: nil, column: nil, message: "macro file is not UTF-8 text")
                }
                imported = MacroDocument(name: url.deletingPathExtension().lastPathComponent, source: source)
            }
            _ = try MacroScript.parse(imported.source)
            do {
                try persist(imported)
            } catch {
                self.error = persistenceErrorMessage(error)
                status = ""
                return
            }
            documents.append(imported)
            documents.sort { $0.updatedAt > $1.updatedAt }
            selectedID = imported.id
            loadDraft(from: imported)
            status = "Imported \(imported.name)."
            error = nil
        } catch let thrownError {
            self.error = localized(thrownError)
            status = ""
        }
    }

    /// Removes only the selected document's own persisted file. A filesystem
    /// failure leaves the library selection and the editable draft untouched.
    func deleteSelected() {
        guard !isPlaying, !isRecording else { return }
        guard let selectedID,
              let document = documents.first(where: { $0.id == selectedID })
        else { return }

        let url = persistedURL(for: document)
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            self.error = "Could not delete macro: \(error.localizedDescription)"
            status = ""
            return
        }

        documents.removeAll { $0.id == document.id }
        if let next = documents.first {
            self.selectedID = next.id
            loadDraft(from: next)
        } else {
            self.selectedID = nil
            draftName = "New Macro"
            draftSource = "-- Add commands here\ntap at 0.5, 0.5\n"
        }
        error = nil
        status = "Deleted \(document.name)."
    }

    func exportMacro() {
        guard let selectedID,
              let document = documents.first(where: { $0.id == selectedID })
        else { return }
        do {
            _ = try MacroScript.parse(draftSource)
            let export = MacroDocument(id: document.id, name: draftName, source: draftSource, updatedAt: Date())
            let panel = NSSavePanel()
            panel.allowedContentTypes = [Self.macroUTType]
            panel.canCreateDirectories = true
            panel.nameFieldStringValue = "\(safeFilename(draftName)).meomacro"
            panel.message = "Export the editable MeoMeoPlayer macro JSON."
            guard panel.runModal() == .OK, let url = panel.url else { return }
            let data = try Self.encoder.encode(export)
            try data.write(to: url, options: .atomic)
            status = "Exported \(draftName)."
            error = nil
        } catch let thrownError {
            self.error = localized(thrownError)
            status = ""
        }
    }

    private func record(_ observation: InputObservation) {
        guard isRecording,
              let model,
              let bridge = recordingBridge,
              bridge === model.bridges[deviceID],
              let session = model.sessions[deviceID],
              session.epoch == recordingEpoch,
              observation.sessionGeneration == recordingGeneration
        else {
            if isRecording {
                stopRecording()
                error = "Recording stopped because the Android session changed."
                status = ""
            }
            return
        }
        let now = observation.timestamp
        if let lastRecordedAt, now.timeIntervalSince(lastRecordedAt) > 0.001 {
            recordingEvents.append(.wait(min(now.timeIntervalSince(lastRecordedAt), MacroLimits.default.maximumDuration)))
        }
        lastRecordedAt = now
        switch observation.payload {
        case .touch(let points, _):
            for point in points {
                recordingEvents.append(.touch(
                    id: point.identifier,
                    at: normalized(x: point.x, y: point.y, bridge: bridge),
                    pressure: point.pressure > 0 ? 1 : 0
                ))
            }
        case .key(let code, let type, let codeType):
            let prefix = codeType.rawValue.lowercased()
            let value = "\(prefix):\(code)"
            switch type {
            case .keydown: recordingEvents.append(.keyDown(value))
            case .keyup: recordingEvents.append(.keyUp(value))
            case .keypress: recordingEvents.append(.key(value))
            }
        case .systemKey(let value):
            recordingEvents.append(.key(value))
        case .text(let value):
            recordingEvents.append(.type(value))
        case .scroll(let x, let y, let dx, let dy):
            recordingEvents.append(.scroll(
                at: normalized(x: x, y: y, bridge: bridge),
                deltaX: Double(dx),
                deltaY: Double(dy)
            ))
        }
        if recordingEvents.count >= MacroLimits.default.maximumExpandedCommands {
            stopRecording()
            error = "Recording reached the 10,000 command limit."
            status = ""
        }
    }

    private func normalized(x: Int, y: Int, bridge: DisplayBridge) -> MacroPoint {
        let size = displaySize(for: bridge)
        let normalizedX = size.width > 1 ? Double(max(0, min(size.width - 1, x))) / Double(size.width - 1) : 0
        let normalizedY = size.height > 1 ? Double(max(0, min(size.height - 1, y))) / Double(size.height - 1) : 0
        return (try? MacroPoint(x: normalizedX, y: normalizedY)) ?? .center
    }

    private func displaySize(for bridge: DisplayBridge) -> (width: Int, height: Int) {
        if bridge.frameSize.width > 1, bridge.frameSize.height > 1 {
            return (Int(bridge.frameSize.width.rounded(.down)), Int(bridge.frameSize.height.rounded(.down)))
        }
        if let configuration = model?.activeConfigurations[deviceID] ?? model?.device(deviceID)?.configuration {
            return (max(1, configuration.displayWidth), max(1, configuration.displayHeight))
        }
        return (1, 1)
    }

    private func expandedCommandCount(_ commands: [MacroCommand]) -> Int {
        commands.reduce(into: 0) { result, command in
            switch command {
            case .repeatCommands(let count, let nested): result += count * expandedCommandCount(nested)
            default: result += 1
            }
        }
    }

    private func loadDraft(from document: MacroDocument) {
        draftName = document.name
        draftSource = document.source
    }

    private var macroDirectory: URL {
        if let baseURL = storageBaseURL ?? model?.store.baseURL {
            return baseURL
                .appendingPathComponent("Macros", isDirectory: true)
                .appendingPathComponent(deviceID.uuidString.lowercased(), isDirectory: true)
        }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("MeoMeoPlayer-Macros", isDirectory: true)
    }

    private func loadDocuments() {
        do {
            try FileManager.default.createDirectory(at: macroDirectory, withIntermediateDirectories: true)
            let urls = try FileManager.default.contentsOfDirectory(at: macroDirectory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension.lowercased() == "json" }
            documents = urls.compactMap { url in
                guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return nil }
                return try? Self.decoder.decode(MacroDocument.self, from: data)
            }.sorted { $0.updatedAt > $1.updatedAt }
        } catch {
            documents = []
            self.error = "Could not load macros: \(error.localizedDescription)"
        }
    }

    private func persist(_ document: MacroDocument) throws {
        try FileManager.default.createDirectory(at: macroDirectory, withIntermediateDirectories: true)
        let data = try Self.encoder.encode(document)
        try data.write(to: persistedURL(for: document), options: .atomic)
    }

    private func persistedURL(for document: MacroDocument) -> URL {
        macroDirectory
            .appendingPathComponent(document.id.uuidString.lowercased())
            .appendingPathExtension("json")
    }

    private func persistenceErrorMessage(_ error: Error) -> String {
        "Could not save macro: \(error.localizedDescription)"
    }

    private func localized(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private func safeFilename(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_. "))
        let value = name.unicodeScalars.map { allowed.contains($0) ? String($0) : "-" }.joined()
        return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "macro" : value
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private static let macroUTType = UTType(exportedAs: "com.meomeoplayer.macro", conformingTo: .json)
}

/// Splits a wait into short slices and validates the Android session between
/// them. A stopped/replaced runtime therefore cannot leave a macro asleep for
/// its entire interval before discovering that its input target is stale.
private struct MacroSessionAwareClock: MacroClock {
    let sink: any MacroExecutionSink
    let fence: MacroSessionFence

    func sleep(for duration: TimeInterval) async throws {
        var remaining = duration
        while remaining > 0 {
            guard await sink.isSessionValid(fence) else { throw MacroScriptError.staleSession }
            let slice = min(remaining, 0.25)
            try await Task.sleep(nanoseconds: UInt64(slice * 1_000_000_000))
            remaining -= slice
        }
        guard await sink.isSessionValid(fence) else { throw MacroScriptError.staleSession }
    }
}

/// Admits a complete macro touch transition before it reaches RuntimeBridge.
///
/// Macro playback owns only the contacts it has acquired through
/// `ControlContactCoordinator`, so every positive frame must contain that
/// complete macro-owned active set.  A release is sent in a separate bounded
/// frame before the next active set.  Keeping this adapter separate from the
/// playback sink makes the all-contacts invariant testable without starting a
/// VM or constructing a DisplayBridge.
internal enum MacroTouchFrameAdmission {
    static func batches(
        active: [TouchPoint],
        released: [TouchPoint] = [],
        maximumPointsPerFrame: Int = ControlContactAllocator.defaultMaximumActiveContacts
    ) -> [[TouchPoint]]? {
        guard active.allSatisfy({ $0.pressure > 0 }),
              released.allSatisfy({ $0.pressure == 0 }) else { return nil }
        return AndroidTouchFrameAdmission.batches(
            manual: [],
            planner: active,
            released: released,
            maximumPointsPerFrame: maximumPointsPerFrame
        )
    }
}

/// The frame-delivery seam used by the macro sink.  It owns the conservative
/// recovery ledger around a transport that only reports local enqueue
/// success: if a release-only frame is accepted and the following active
/// frame fails, both the committed and candidate contacts remain available to
/// the bounded cleanup path.
internal struct MacroTouchFrameDelivery {
    typealias ActiveTouch = (physicalID: Int, point: MacroPoint)

    private(set) var recoveryTouches: [Int: ActiveTouch] = [:]
    private(set) var recoveryTouchPoints: [Int: TouchPoint] = [:]

    @discardableResult
    mutating func send(
        active source: [Int: ActiveTouch],
        committed: [Int: ActiveTouch],
        released: [TouchPoint],
        pixelPoint: (MacroPoint) -> (x: Int, y: Int),
        sendFrame: ([TouchPoint]) -> Bool,
        digitalActiveLogicalIDs: Set<Int> = []
    ) -> Bool {
        let activePoints = source.map { logicalID, active in
            let pixel = pixelPoint(active.point)
            // Manual `touch ... pressure 0...1` playback historically uses
            // the raw positive sentinel here.  Only tap/swipe callers opt a
            // logical contact into the full AEMU digital pressure.
            if digitalActiveLogicalIDs.contains(logicalID) {
                return TouchPoint.digital(identifier: active.physicalID, x: pixel.x, y: pixel.y)
            }
            return TouchPoint(identifier: active.physicalID, x: pixel.x, y: pixel.y, pressure: 1)
        }
        guard let frames = MacroTouchFrameAdmission.batches(active: activePoints, released: released) else {
            retainRecoveryTouches(source: source, committed: committed, released: released)
            return false
        }
        for frame in frames {
            guard sendFrame(frame) else {
                // The transport only reports enqueue acceptance.  A prior
                // frame in this transition may already be in flight, so the
                // full committed/candidate union must survive for cleanup.
                retainRecoveryTouches(source: source, committed: committed, released: released)
                return false
            }
        }
        clearRecoveredTouches(afterSending: source, released: released)
        return true
    }

    private mutating func retainRecoveryTouches(
        source: [Int: ActiveTouch],
        committed: [Int: ActiveTouch],
        released: [TouchPoint]
    ) {
        var ledger = recoveryTouches
        for (logicalID, active) in committed {
            ledger[logicalID] = active
        }
        for (logicalID, active) in source {
            ledger[logicalID] = active
        }
        recoveryTouches = ledger
        let knownPhysicalIDs = Set(ledger.values.map { $0.physicalID })
        for point in released where !knownPhysicalIDs.contains(point.identifier) {
            recoveryTouchPoints[point.identifier] = point
        }
    }

    private mutating func clearRecoveredTouches(
        afterSending source: [Int: ActiveTouch],
        released: [TouchPoint]
    ) {
        let releasedIDs = Set(released.map(\.identifier))
        recoveryTouches = recoveryTouches.filter { logicalID, active in
            !releasedIDs.contains(active.physicalID) && source[logicalID] == nil
        }
        for identifier in releasedIDs {
            recoveryTouchPoints.removeValue(forKey: identifier)
        }
    }
}

/// The bounded result of releasing macro-owned input.  The bridge reports
/// local enqueue acceptance only, so an exhausted result is deliberately
/// distinct from a successful release and never implies guest delivery.
internal enum MacroCleanupOutcome: Equatable, Sendable {
    case released(touches: Int, keys: Int)
    case exhausted(unresolvedTouches: Int, unresolvedKeys: Int, attempts: Int)
    case sessionUnavailable(unresolvedTouches: Int, unresolvedKeys: Int)

    var requiresRecovery: Bool {
        switch self {
        case .released:
            return false
        case let .exhausted(unresolvedTouches, unresolvedKeys, _),
             let .sessionUnavailable(unresolvedTouches, unresolvedKeys):
            return unresolvedTouches > 0 || unresolvedKeys > 0
        }
    }

    var unresolvedTouchCount: Int {
        switch self {
        case .released:
            return 0
        case let .exhausted(unresolvedTouches, _, _),
             let .sessionUnavailable(unresolvedTouches, _):
            return unresolvedTouches
        }
    }

    var unresolvedKeyCount: Int {
        switch self {
        case .released:
            return 0
        case let .exhausted(_, unresolvedKeys, _),
             let .sessionUnavailable(_, unresolvedKeys):
            return unresolvedKeys
        }
    }

    var userMessage: String {
        switch self {
        case .released:
            return ""
        case .exhausted:
            return "Android may still have touches or keys held down. Restart Android before running another macro."
        case .sessionUnavailable:
            return "Android stopped before it could release all input. Restart Android before running another macro."
        }
    }
}

/// Runs the same bounded release policy used by the production macro sink.
/// Each callback reports only local transport enqueue acceptance; this helper
/// intentionally makes no guest-acknowledgement claim.
internal enum MacroCleanupRecovery {
    static let maximumAttempts = 3

    static func run(
        touchReleases: [TouchPoint],
        keyCodes: [Int],
        sendTouch: ([TouchPoint]) -> Bool,
        sendKey: (Int) -> Bool
    ) -> MacroCleanupOutcome {
        let touchIDs = Set(touchReleases.map(\.identifier))
        var touchAccepted = true
        if !touchReleases.isEmpty {
            touchAccepted = false
            for _ in 0..<maximumAttempts {
                if sendTouch(touchReleases) {
                    touchAccepted = true
                    break
                }
            }
        }

        var unresolvedKeys = 0
        for code in Set(keyCodes) {
            var accepted = false
            for _ in 0..<maximumAttempts {
                if sendKey(code) {
                    accepted = true
                    break
                }
            }
            if !accepted {
                unresolvedKeys += 1
            }
        }

        let unresolvedTouches = touchAccepted ? 0 : touchIDs.count
        guard unresolvedTouches > 0 || unresolvedKeys > 0 else {
            return .released(touches: touchIDs.count, keys: Set(keyCodes).count)
        }
        return .exhausted(
            unresolvedTouches: unresolvedTouches,
            unresolvedKeys: unresolvedKeys,
            attempts: maximumAttempts
        )
    }
}

@MainActor
private final class MacroExecutionSinkAdapter: MacroExecutionSink {
    weak var model: AppModel?
    let deviceID: UUID
    let expectedEpoch: UUID
    weak var bridge: DisplayBridge?
    let client: ADBClient
    let contactCoordinator: ControlContactCoordinator
    private let playbackGenerationFence: MacroPlaybackGenerationFence
    private let playbackGeneration: UInt64
    private var presentationChangeObserverToken: UUID?
    private var activeTouches: [Int: (physicalID: Int, point: MacroPoint)] = [:]
    /// Contacts that were part of a transition whose frame delivery stopped
    /// after an accepted prefix.  `sendLogicalTouch` only acknowledges local
    /// enqueueing, so keep the union of the committed and candidate sets until
    /// the bounded release path has had a chance to clear them.
    private var touchDelivery = MacroTouchFrameDelivery()
    private var activeKeys: Set<String> = []
    private var nextEphemeralLogicalID = ControlContactID.macroLogicalRange.upperBound

    init(
        model: AppModel,
        deviceID: UUID,
        expectedEpoch: UUID,
        bridge: DisplayBridge,
        client: ADBClient,
        contactCoordinator: ControlContactCoordinator,
        playbackGenerationFence: MacroPlaybackGenerationFence
    ) {
        self.model = model
        self.deviceID = deviceID
        self.expectedEpoch = expectedEpoch
        self.bridge = bridge
        self.client = client
        self.contactCoordinator = contactCoordinator
        self.playbackGenerationFence = playbackGenerationFence
        self.playbackGeneration = playbackGenerationFence.generation
    }

    func installPresentationChangeObserver() {
        guard presentationChangeObserverToken == nil else { return }
        presentationChangeObserverToken = bridge?.addGuestDisplayPresentationChangeObserver { [weak self] oldTransform, _ in
            self?.presentationWillChange(from: oldTransform)
        }
    }

    func removePresentationChangeObserver() {
        guard let token = presentationChangeObserverToken else { return }
        bridge?.removeGuestDisplayPresentationChangeObserver(token)
        presentationChangeObserverToken = nil
    }

    /// Runs synchronously before DisplayBridge publishes a new mapping. The
    /// playback fence prevents queued macro commands from acquiring a new
    /// contact, while releases still use the old logical transform.
    private func presentationWillChange(from oldTransform: GuestDisplayPresentationTransform?) {
        playbackGenerationFence.invalidate()
        releaseActiveInputsIfSessionValid(using: oldTransform)
    }

    func isSessionValid(_ fence: MacroSessionFence) async -> Bool {
        guard fence.id == expectedEpoch,
              playbackGenerationFence.accepts(playbackGeneration),
              let model,
              model.phase(deviceID) == .running,
              let current = model.sessions[deviceID],
              current.epoch == expectedEpoch,
              let currentBridge = model.bridges[deviceID],
              currentBridge === bridge,
              model.runtime.isRunning(session: current)
        else { return false }
        return true
    }

    func tap(at point: MacroPoint) async throws {
        try ensureSession()
        let pixel = pixelPoint(point)
        let (logicalID, physicalID) = try acquireEphemeralTouch(point: point)
        var pressed = activeTouches
        pressed[logicalID] = (physicalID, point)
        guard sendMacroTouchFrames(
            active: pressed,
            digitalActiveLogicalIDs: [logicalID]
        ) else {
            throw MacroScriptError.staleSession
        }

        activeTouches = pressed
        var released = activeTouches
        released.removeValue(forKey: logicalID)
        guard sendMacroTouchFrames(
            active: released,
            released: [TouchPoint(identifier: physicalID, x: pixel.x, y: pixel.y, pressure: 0)]
        ) else {
            throw MacroScriptError.staleSession
        }
        activeTouches = released
        contactCoordinator.releaseMacro(logicalID: logicalID)
    }

    func swipe(from: MacroPoint, to: MacroPoint, duration: TimeInterval) async throws {
        try ensureSession()
        let finish = pixelPoint(to)
        let (logicalID, physicalID) = try acquireEphemeralTouch(point: from)
        var pressed = activeTouches
        pressed[logicalID] = (physicalID, from)
        guard sendMacroTouchFrames(
            active: pressed,
            digitalActiveLogicalIDs: [logicalID]
        ) else {
            throw MacroScriptError.staleSession
        }
        activeTouches = pressed
        do {
            if duration > 0 { try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000)) }
            try ensureSession()

            var moved = activeTouches
            moved[logicalID] = (physicalID, to)
            guard sendMacroTouchFrames(
                active: moved,
                digitalActiveLogicalIDs: [logicalID]
            ) else {
                throw MacroScriptError.staleSession
            }

            var released = moved
            released.removeValue(forKey: logicalID)
            guard sendMacroTouchFrames(
                active: released,
                released: [TouchPoint(identifier: physicalID, x: finish.x, y: finish.y, pressure: 0)]
            ) else {
                throw MacroScriptError.staleSession
            }
            activeTouches = released
            contactCoordinator.releaseMacro(logicalID: logicalID)
        } catch {
            // The sink may have other macro contacts held by the same
            // script.  Release the complete committed set so a cancelled or
            // stale swipe cannot strand a second finger.
            releaseActiveInputsIfSessionValid()
            throw error
        }
    }

    func touch(id: Int, at point: MacroPoint, pressure: Double) async throws {
        try ensureSession()
        let pixel = pixelPoint(point)
        guard ControlContactID.macroLogicalRange.contains(id) else {
            throw MacroScriptError.invalidValue(
                line: nil,
                column: nil,
                field: "touch id",
                message: "must be a logical contact ID from 0 through 1024"
            )
        }
        if pressure > 0 {
            let existing = activeTouches[id]
            let physicalID = try existing?.physicalID ?? acquireTouch(logicalID: id, point: point)
            var updated = activeTouches
            updated[id] = (physicalID, point)
            guard sendMacroTouchFrames(active: updated) else {
                throw MacroScriptError.staleSession
            }
            activeTouches = updated
        } else if let active = activeTouches[id] {
            var remaining = activeTouches
            remaining.removeValue(forKey: id)
            guard sendMacroTouchFrames(
                active: remaining,
                released: [TouchPoint(identifier: active.physicalID, x: pixel.x, y: pixel.y, pressure: 0)]
            ) else {
                throw MacroScriptError.staleSession
            }
            activeTouches = remaining
            contactCoordinator.releaseMacro(logicalID: id)
        }
    }

    func scroll(at point: MacroPoint, deltaX: Double, deltaY: Double) async throws {
        try ensureSession()
        guard let bridge else { throw MacroScriptError.staleSession }
        let pixel = pixelPoint(point)
        guard bridge.sendLogicalScroll(
            x: pixel.x,
            y: pixel.y,
            dx: Int(deltaX.rounded()),
            dy: Int(deltaY.rounded())
        ) else { throw MacroScriptError.staleSession }
    }

    func key(_ key: String) async throws {
        try ensureSession()
        guard let bridge else { throw MacroScriptError.staleSession }
        if let named = Self.systemKeyName(key) {
            guard bridge.systemKey(named) else { throw MacroScriptError.staleSession }
            return
        }
        guard bridge.key(code: try Self.physicalKeyCode(key), type: .keypress, codeType: .mac) else {
            throw MacroScriptError.staleSession
        }
    }

    func keyDown(_ key: String) async throws {
        try ensureSession()
        guard let bridge else { throw MacroScriptError.staleSession }
        let code = try Self.physicalKeyCode(key)
        guard bridge.key(code: code, type: .keydown, codeType: .mac) else {
            throw MacroScriptError.staleSession
        }
        activeKeys.insert(key)
    }

    func keyUp(_ key: String) async throws {
        try ensureSession()
        guard let bridge else { throw MacroScriptError.staleSession }
        let code = try Self.physicalKeyCode(key)
        guard bridge.key(code: code, type: .keyup, codeType: .mac) else {
            // Keep the local ledger intact when enqueueing the release fails;
            // the bounded cleanup path can still retry it while the runtime
            // session remains valid.
            throw MacroScriptError.staleSession
        }
        activeKeys.remove(key)
    }

    func type(_ text: String) async throws {
        try ensureSession()
        guard let bridge else { throw MacroScriptError.staleSession }
        bridge.text(text)
    }

    func launch(_ packageID: String) async throws {
        try ensureSession()
        _ = try await client.launch(package: packageID)
        try ensureSession()
    }

    func hold(key: String, duration: TimeInterval) async throws {
        try await keyDown(key)
        do {
            if duration > 0 { try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000)) }
            try ensureSession()
            try await keyUp(key)
        } catch {
            if sessionIsValidNow(), let bridge, let code = try? Self.physicalKeyCode(key) {
                // A failed release remains in `activeKeys` until this retry
                // is accepted. If it is still rejected, the enclosing run
                // cleanup retains ownership for its bounded retry window.
                if bridge.key(code: code, type: .keyup, codeType: .mac) {
                    activeKeys.remove(key)
                }
            }
            throw error
        }
    }

    @discardableResult
    func releaseActiveInputsIfSessionValid(using transformOverride: GuestDisplayPresentationTransform? = nil) -> MacroCleanupOutcome {
        guard runtimeSessionIsValidNow(), let bridge else {
            let unresolvedTouchIDs = Set(touchDelivery.recoveryTouches.values.map(\.physicalID))
                .union(touchDelivery.recoveryTouchPoints.keys)
                .union(activeTouches.values.map(\.physicalID))
            for id in Set(activeTouches.keys).union(touchDelivery.recoveryTouches.keys) {
                contactCoordinator.releaseMacro(logicalID: id)
            }
            activeTouches.removeAll()
            touchDelivery = MacroTouchFrameDelivery()
            let unresolvedKeys = activeKeys.count
            activeKeys.removeAll()
            guard !unresolvedTouchIDs.isEmpty || unresolvedKeys > 0 else {
                return .released(touches: 0, keys: 0)
            }
            return .sessionUnavailable(
                unresolvedTouches: unresolvedTouchIDs.count,
                unresolvedKeys: unresolvedKeys
            )
        }
        var touchLedger = touchDelivery.recoveryTouches
        for (logicalID, active) in activeTouches {
            touchLedger[logicalID] = active
        }
        var releasesByPhysicalID: [Int: TouchPoint] = [:]
        for active in touchLedger.values {
            let pixel = pixelPoint(active.point, using: transformOverride)
            releasesByPhysicalID[active.physicalID] = TouchPoint(
                identifier: active.physicalID,
                x: pixel.x,
                y: pixel.y,
                pressure: 0
            )
        }
        for point in touchDelivery.recoveryTouchPoints.values where releasesByPhysicalID[point.identifier] == nil {
            releasesByPhysicalID[point.identifier] = point
        }
        let releases = releasesByPhysicalID.values.sorted { $0.identifier < $1.identifier }

        let cleanup = MacroCleanupRecovery.run(
            touchReleases: releases,
            keyCodes: activeKeys.compactMap { try? Self.physicalKeyCode($0) },
            sendTouch: { [weak self] releasePoints in
                self?.sendMacroTouchFrames(active: [:], released: releasePoints) ?? false
            },
            sendKey: { code in
                bridge.key(code: code, type: .keyup, codeType: .mac)
            }
        )

        // A release that was accepted locally is safe to remove from the
        // host-side ledger.  If a bounded retry is exhausted, retain the
        // unresolved domain so a later cleanup can retry it and block a new
        // macro in this same runtime epoch instead of creating a ghost input.
        if cleanup.unresolvedTouchCount == 0 {
            for logicalID in touchLedger.keys {
                contactCoordinator.releaseMacro(logicalID: logicalID)
            }
            activeTouches.removeAll()
            touchDelivery = MacroTouchFrameDelivery()
        }
        if cleanup.unresolvedKeyCount == 0 {
            activeKeys.removeAll()
        }
        return cleanup
    }

    /// Sends a complete macro-owned active set, optionally followed by
    /// explicit releases.  `AndroidTouchFrameAdmission` keeps the wire limit
    /// at ten points and emits release-only batches before the next active
    /// batch, so omitted macro contacts are never interpreted as accidental
    /// releases by the guest input path.
    private func sendMacroTouchFrames(
        active source: [Int: (physicalID: Int, point: MacroPoint)],
        released: [TouchPoint] = [],
        digitalActiveLogicalIDs: Set<Int> = []
    ) -> Bool {
        guard let bridge else {
            // No transport exists, so preserve the committed and candidate
            // sets for the caller's host-side cleanup path.
            var delivery = touchDelivery
            _ = delivery.send(
                active: source,
                committed: activeTouches,
                released: released,
                pixelPoint: { self.pixelPoint($0) },
                sendFrame: { _ in false },
                digitalActiveLogicalIDs: digitalActiveLogicalIDs
            )
            touchDelivery = delivery
            return false
        }
        return touchDelivery.send(
            active: source,
            committed: activeTouches,
            released: released,
            pixelPoint: { self.pixelPoint($0) },
            sendFrame: { bridge.sendLogicalTouch($0) },
            digitalActiveLogicalIDs: digitalActiveLogicalIDs
        )
    }

    private func acquireTouch(logicalID: Int, point: MacroPoint) throws -> Int {
        guard ControlContactID.macroLogicalRange.contains(logicalID) else {
            throw MacroScriptError.invalidValue(
                line: nil,
                column: nil,
                field: "touch id",
                message: "must be a logical contact ID from 0 through 1024"
            )
        }
        guard let physicalID = contactCoordinator.acquireMacro(logicalID: logicalID) else {
            throw MacroScriptError.invalidValue(
                line: nil,
                column: nil,
                field: "touch id",
                message: "no physical Android contact slot is available"
            )
        }
        return physicalID
    }

    /// Tap and swipe commands do not expose a logical ID. Allocate a free
    /// logical value instead of borrowing ID 0, so an explicit `touch 0`
    /// held by the same script cannot be released accidentally.
    private func acquireEphemeralTouch(point: MacroPoint) throws -> (logicalID: Int, physicalID: Int) {
        let range = ControlContactID.macroLogicalRange
        for offset in 0..<range.count {
            let candidate = range.upperBound - ((nextEphemeralLogicalID - range.lowerBound + offset) % range.count)
            guard activeTouches[candidate] == nil else { continue }
            if let physicalID = contactCoordinator.acquireMacro(logicalID: candidate) {
                nextEphemeralLogicalID = candidate == range.lowerBound ? range.upperBound : candidate - 1
                return (candidate, physicalID)
            }
            break
        }
        throw MacroScriptError.invalidValue(
            line: nil,
            column: nil,
            field: "touch",
            message: "no physical Android contact slot is available"
        )
    }

    func isSessionStillValid() -> Bool {
        sessionIsValidNow()
    }

    /// Closes this playback generation before the controller actor is
    /// cancelled. The release path deliberately uses the runtime session
    /// check, so final key/touch-up events can still be sent after this fence
    /// has been invalidated.
    func invalidateBeforeRelease() {
        playbackGenerationFence.invalidate()
    }

    private func ensureSession() throws {
        guard sessionIsValidNow() else { throw MacroScriptError.staleSession }
    }

    private func sessionIsValidNow() -> Bool {
        guard playbackGenerationFence.accepts(playbackGeneration) else { return false }
        return runtimeSessionIsValidNow()
    }

    private func runtimeSessionIsValidNow() -> Bool {
        guard let model,
              model.phase(deviceID) == .running,
              let current = model.sessions[deviceID],
              current.epoch == expectedEpoch,
              let bridge,
              model.bridges[deviceID] === bridge,
              model.runtime.isRunning(session: current)
        else { return false }
        return true
    }

    private func pixelPoint(
        _ point: MacroPoint,
        using transformOverride: GuestDisplayPresentationTransform? = nil
    ) -> (x: Int, y: Int) {
        let size: (width: Int, height: Int)
        if let transformOverride {
            size = (transformOverride.logicalSize.width, transformOverride.logicalSize.height)
        } else if let bridge, bridge.frameSize.width > 1, bridge.frameSize.height > 1 {
            size = (Int(bridge.frameSize.width.rounded(.down)), Int(bridge.frameSize.height.rounded(.down)))
        } else if let configuration = model?.activeConfigurations[deviceID] ?? model?.device(deviceID)?.configuration {
            size = (max(1, configuration.displayWidth), max(1, configuration.displayHeight))
        } else {
            size = (1, 1)
        }
        return (
            Int((point.x * Double(max(0, size.width - 1))).rounded()),
            Int((point.y * Double(max(0, size.height - 1))).rounded())
        )
    }

    private static func systemKeyName(_ key: String) -> String? {
        switch key.lowercased().replacingOccurrences(of: " ", with: "") {
        case "back", "goback": return "GoBack"
        case "home", "gohome": return "GoHome"
        case "recent", "recentapps", "appswitch": return "AppSwitch"
        case "power": return "Power"
        default: return nil
        }
    }

    private static func physicalKeyCode(_ value: String) throws -> Int {
        let lower = value.lowercased()
        guard lower.hasPrefix("mac:") else {
            throw MacroScriptError.invalidValue(line: nil, column: nil, field: "physical key", message: "use mac:<keycode> or mac:<letter>")
        }
        let token = String(lower.dropFirst(4))
        if let code = Int(token), (0...127).contains(code) { return code }
        if let code = macKeyCodes[token] { return code }
        throw MacroScriptError.invalidValue(line: nil, column: nil, field: "physical key", message: "unknown macOS key \"\(token)\"")
    }

    private static let macKeyCodes: [String: Int] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32,
        "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "[": 33, "return": 36, "enter": 36, "tab": 48,
        "space": 49, "delete": 51, "escape": 53, "left": 123, "right": 124, "down": 125, "up": 126
    ]
}
