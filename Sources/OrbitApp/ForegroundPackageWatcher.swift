import Foundation
import EmulatorPlatform

/// Identifies the foreground Android package from one initial activity
/// snapshot and one long-lived events-buffer logcat stream. It never polls on
/// a display frame and deliberately retains only package/component identity,
/// not notification text, URLs, or user content.
@MainActor
final class ForegroundPackageWatcher: ObservableObject {
    @Published private(set) var packageIdentifier: String?
    @Published private(set) var componentIdentifier: String?
    @Published private(set) var status = ""

    private var process: Process?
    private var outputPipe: Pipe?
    private var lineBuffer = Data()
    private var generation = UUID()
    private var sessionEpoch: UUID?

    func start(
        client: ADBClient,
        expectedEpoch: UUID,
        expectedBootID: String,
        sessionIsCurrent: @escaping @MainActor () -> Bool
    ) {
        stop()
        guard !expectedBootID.isEmpty else {
            status = "Foreground tracking is waiting for Android boot identity."
            return
        }
        let token = beginTracking(for: expectedEpoch)
        status = "Reading the current Android app…"
        Task { @MainActor [weak self] in
            do {
                guard let self,
                      self.acceptsTracking(token: token, expectedEpoch: expectedEpoch),
                      sessionIsCurrent() else { return }
                let beforeBoot = try await client.bootID()
                guard beforeBoot == expectedBootID,
                      self.acceptsTracking(token: token, expectedEpoch: expectedEpoch),
                      sessionIsCurrent() else {
                    throw ADBClientError.sessionChanged
                }
                let snapshot = try await client.shell(
                    ["dumpsys", "activity", "activities"],
                    maxOutputBytes: 2 * 1_048_576
                )
                guard self.generation == token,
                      self.acceptsTracking(token: token, expectedEpoch: expectedEpoch),
                      sessionIsCurrent() else { return }
                let afterBoot = try await client.bootID()
                guard afterBoot == expectedBootID,
                      self.acceptsTracking(token: token, expectedEpoch: expectedEpoch),
                      sessionIsCurrent() else {
                    throw ADBClientError.sessionChanged
                }
                self.applyIfCurrent(
                    Self.parse(snapshot), token: token, expectedEpoch: expectedEpoch
                )

                let adb = await client.adb
                let serial = await client.serial
                let serverPort = await client.serverPort
                guard !serial.isEmpty,
                      !serial.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }),
                      self.acceptsTracking(token: token, expectedEpoch: expectedEpoch),
                      sessionIsCurrent() else { return }
                self.launchStream(
                    adb: adb,
                    serial: serial,
                    serverPort: serverPort,
                    token: token,
                    expectedEpoch: expectedEpoch,
                    sessionIsCurrent: sessionIsCurrent
                )
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.acceptsTracking(token: token, expectedEpoch: expectedEpoch) else { return }
                self.clearIdentity()
                self.status = "Foreground tracking unavailable: \(error.localizedDescription)"
            }
        }
    }

    func stop() {
        invalidateTracking()
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        outputPipe = nil
        if let process, process.isRunning { process.terminate() }
        self.process = nil
        lineBuffer.removeAll(keepingCapacity: false)
        clearIdentity()
        status = ""
    }

    /// Starts a new fenced observation generation. `start` calls `stop` first,
    /// so an old asynchronous snapshot or logcat callback cannot publish an
    /// identity into the replacement session.
    @discardableResult
    func beginTracking(for expectedEpoch: UUID) -> UUID {
        let token = UUID()
        generation = token
        sessionEpoch = expectedEpoch
        return token
    }

    /// The generation and session epoch are checked together at every async
    /// callback boundary. Keeping the check in one method also makes the
    /// replacement-session behavior directly testable without starting ADB.
    func acceptsTracking(token: UUID, expectedEpoch: UUID) -> Bool {
        generation == token && sessionEpoch == expectedEpoch
    }

    private func invalidateTracking() {
        generation = UUID()
        sessionEpoch = nil
    }

    private func clearIdentity() {
        packageIdentifier = nil
        componentIdentifier = nil
    }

    private func launchStream(
        adb: URL,
        serial: String,
        serverPort: Int?,
        token: UUID,
        expectedEpoch: UUID,
        sessionIsCurrent: @escaping @MainActor () -> Bool
    ) {
        var arguments: [String] = []
        if let serverPort {
            guard (1...65_535).contains(serverPort) else {
                status = "Foreground tracking has an invalid ADB port."
                return
            }
            arguments += ["-H", "127.0.0.1", "-P", String(serverPort)]
        }
        arguments += ["-s", serial, "shell", "logcat", "-b", "events", "-v", "brief", "-T", "1"]

        let process = Process()
        process.executableURL = adb
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self,
                      self.acceptsTracking(token: token, expectedEpoch: expectedEpoch),
                      sessionIsCurrent() else { return }
                self.consume(data, token: token, expectedEpoch: expectedEpoch)
            }
        }
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.acceptsTracking(token: token, expectedEpoch: expectedEpoch) else { return }
                self.outputPipe?.fileHandleForReading.readabilityHandler = nil
                self.outputPipe = nil
                self.process = nil
                self.clearIdentity()
                if sessionIsCurrent() {
                    self.status = "Foreground tracking stopped; the Android session changed."
                }
            }
        }
        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            clearIdentity()
            status = "Foreground tracking unavailable: \(error.localizedDescription)"
            return
        }
        self.process = process
        self.outputPipe = pipe
        status = "Watching the current Android app."
    }

    func consume(_ data: Data, token: UUID, expectedEpoch: UUID) {
        guard acceptsTracking(token: token, expectedEpoch: expectedEpoch) else { return }
        guard data.count <= 256 * 1_024 else {
            lineBuffer.removeAll(keepingCapacity: true)
            clearIdentity()
            return
        }
        lineBuffer.append(data)
        if lineBuffer.count > 256 * 1_024 {
            clearIdentity()
            if let newline = lineBuffer.lastIndex(of: 0x0A) {
                lineBuffer.removeSubrange(..<lineBuffer.index(after: newline))
            } else {
                lineBuffer.removeAll(keepingCapacity: true)
            }
        }
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            let line = Data(lineBuffer[..<newline])
            lineBuffer.removeSubrange(...newline)
            switch Self.classifyStreamLine(String(decoding: line, as: UTF8.self)) {
            case .unrelated:
                continue
            case let .identity(package, component):
                applyIfCurrent(
                    (package: package, component: component),
                    token: token,
                    expectedEpoch: expectedEpoch
                )
            case .malformedForeground:
                applyIfCurrent(nil, token: token, expectedEpoch: expectedEpoch)
            }
        }
    }

    func applyIfCurrent(
        _ identity: (package: String, component: String)?,
        token: UUID,
        expectedEpoch: UUID
    ) {
        guard acceptsTracking(token: token, expectedEpoch: expectedEpoch) else { return }
        apply(identity)
    }

    func apply(_ identity: (package: String, component: String)?) {
        guard let identity else {
            clearIdentity()
            return
        }
        guard packageIdentifier != identity.package || componentIdentifier != identity.component else { return }
        packageIdentifier = identity.package
        componentIdentifier = identity.component
    }

    enum StreamObservation {
        case unrelated
        case identity(package: String, component: String)
        case malformedForeground
    }

    static func classifyStreamLine(_ text: String) -> StreamObservation {
        let lowercased = text.lowercased()
        let isForegroundEvent = lowercased.contains("wm_set_resumed_activity") ||
            lowercased.contains("wm_resume_activity") ||
            lowercased.contains("am_resume_activity")
        guard isForegroundEvent else { return .unrelated }
        guard let identity = parse(text) else { return .malformedForeground }
        return .identity(package: identity.package, component: identity.component)
    }

    static func parse(_ text: String) -> (package: String, component: String)? {
        let pattern = #"([A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z0-9_]+)+)/(\.?[A-Za-z][A-Za-z0-9_.$]*)"#
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let source = preferredActivityLine(in: text),
              let match = expression.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let packageRange = Range(match.range(at: 1), in: source),
              let componentRange = Range(match.range(at: 2), in: source) else { return nil }
        let package = String(source[packageRange])
        let rawComponent = String(source[componentRange])
        let component = rawComponent.hasPrefix(".") ? package + rawComponent : rawComponent
        return (package, "\(package)/\(component)")
    }

    private static func preferredActivityLine(in text: String) -> String? {
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        let preferred = lines.first {
            let line = $0.lowercased()
            return line.contains("mresumedactivity") ||
                line.contains("resumedactivity") ||
                line.contains("wm_set_resumed_activity") ||
                line.contains("wm_resume_activity") ||
                line.contains("am_resume_activity")
        }
        return preferred ?? lines.first
    }
}
