import Foundation

/// The bounded readiness handshake used before the host attaches the Android
/// display bridge.  Android boot properties can briefly be unavailable while
/// ADB is restarting, so a failed probe is retried until the monotonic boot
/// deadline.  The session fence is checked on both sides of every asynchronous
/// probe; a result from an old emulator epoch can therefore never open a
/// display connection for a replacement process.
public enum AndroidStartupPolicy {
    /// The first boot may include userdata setup and package initialization.
    /// Keep this finite so a broken image cannot leave the host in a permanent
    /// booting state.
    public static let bootTimeout: Duration = .seconds(600)

    /// The emulator's controller must stay alive for the entire boot window.
    /// This is intentionally longer than the boot deadline, with a finite cap
    /// for a genuinely wedged display connection.
    public static let grpcIdleTimeoutSeconds = 900

    public struct Configuration: Sendable, Equatable {
        public let bootTimeout: Duration
        public let pollInterval: Duration

        public init(
            bootTimeout: Duration = AndroidStartupPolicy.bootTimeout,
            pollInterval: Duration = .seconds(1)
        ) {
            self.bootTimeout = bootTimeout
            self.pollInterval = pollInterval
        }

        public static let `default` = Configuration()
    }

    public enum Error: LocalizedError, Equatable, Sendable {
        case invalidConfiguration
        case timedOut
        case sessionChanged

        public var errorDescription: String? {
            switch self {
            case .invalidConfiguration:
                return "Android startup readiness configuration is invalid."
            case .timedOut:
                return "Android did not become ready before the startup deadline."
            case .sessionChanged:
                return "The Android session changed during startup."
            }
        }
    }

    /// Wait until the guest reports Android boot completion.
    ///
    /// `isBooted` is deliberately supplied by the caller so the policy stays
    /// independent of ADB and can be exercised without launching a guest.
    /// Errors from an individual probe are treated as transient ADB failures;
    /// cancellation and a stale session epoch remain terminal. The elapsed
    /// value passed to `progress` is monotonic seconds since the first probe.
    @MainActor
    public static func waitUntilBooted(
        configuration: Configuration = .default,
        isBooted: @escaping () async throws -> Bool,
        sessionIsCurrent: @escaping () -> Bool,
        progress: @escaping (TimeInterval) -> Void = { _ in }
    ) async throws {
        guard configuration.bootTimeout > .zero,
              configuration.pollInterval > .zero else {
            throw Error.invalidConfiguration
        }

        let clock = ContinuousClock()
        let started = clock.now
        let deadline = started.advanced(by: configuration.bootTimeout)

        while clock.now < deadline {
            try Task.checkCancellation()
            guard sessionIsCurrent() else { throw Error.sessionChanged }

            let elapsed = durationSeconds(started.duration(to: clock.now))
            progress(elapsed)
            if clock.now >= deadline { break }

            do {
                if try await isBooted() {
                    try Task.checkCancellation()
                    guard sessionIsCurrent() else { throw Error.sessionChanged }
                    // A probe that began before the deadline can finish after
                    // it. Do not let that late result open the display gate.
                    guard clock.now < deadline else { break }
                    return
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as Error {
                throw error
            } catch {
                // ADB can briefly report a transport, daemon, or unavailable
                // property error while Android services are coming up. The
                // next bounded probe is the recovery path for those failures.
            }

            try Task.checkCancellation()
            guard sessionIsCurrent() else { throw Error.sessionChanged }
            let remaining = clock.now.duration(to: deadline)
            if remaining <= .zero { break }
            try await Task.sleep(for: min(configuration.pollInterval, remaining))
        }

        try Task.checkCancellation()
        guard sessionIsCurrent() else { throw Error.sessionChanged }
        throw Error.timedOut
    }

    private static func durationSeconds(_ duration: Duration) -> TimeInterval {
        let components = duration.components
        return TimeInterval(components.seconds)
            + TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
