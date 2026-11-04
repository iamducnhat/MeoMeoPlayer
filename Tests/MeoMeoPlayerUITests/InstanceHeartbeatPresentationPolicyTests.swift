import XCTest
import Combine
@testable import OrbitApp
import EmulatorCore

final class InstanceHeartbeatPresentationPolicyTests: XCTestCase {
    private let deviceID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
    private let intentID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private let runtimeEpoch = UUID(uuidString: "99999999-8888-7777-6666-555555555555")!
    private let heartbeatDate = Date(timeIntervalSince1970: 1_800_000_000)

    func testPublishedValuePolicyDetectsOnlyChangedValues() {
        let values = [deviceID: "emulator-5556"]

        XCTAssertFalse(
            InstancePublishedValuePolicy.shouldSet(
                "emulator-5556",
                for: deviceID,
                in: values
            )
        )
        XCTAssertEqual(values, [deviceID: "emulator-5556"])

        XCTAssertTrue(
            InstancePublishedValuePolicy.shouldSet(
                "emulator-5557",
                for: deviceID,
                in: values
            )
        )
    }

    func testPublishedOptionalValuePolicyDetectsRemovalOnlyWhenValueChanges() {
        let values = [deviceID: "emulator-5556"]

        XCTAssertTrue(
            InstancePublishedValuePolicy.shouldSetOptional(
                nil,
                for: deviceID,
                in: values
            )
        )

        let emptyValues: [UUID: String] = [:]
        XCTAssertFalse(
            InstancePublishedValuePolicy.shouldSetOptional(
                nil,
                for: deviceID,
                in: emptyValues
            )
        )
    }

    func testPublishedDictionaryGuardDoesNotEmitForEqualValue() {
        let probe = PublishedDictionaryProbe(values: [deviceID: "emulator-5556"])
        let expectation = expectation(description: "changed value is published")
        var emissions = 0
        let cancellable = probe.$values
            .dropFirst()
            .sink { _ in
                emissions += 1
                expectation.fulfill()
            }
        defer { cancellable.cancel() }

        if InstancePublishedValuePolicy.shouldSet(
            "emulator-5556",
            for: deviceID,
            in: probe.values
        ) {
            probe.values[deviceID] = "emulator-5556"
        }
        XCTAssertEqual(emissions, 0)

        if InstancePublishedValuePolicy.shouldSet(
            "emulator-5557",
            for: deviceID,
            in: probe.values
        ) {
            probe.values[deviceID] = "emulator-5557"
        }
        wait(for: [expectation], timeout: 1)
        XCTAssertEqual(emissions, 1)
    }

    func testWarningPolicySuppressesOnlyTheExactRejectedHeartbeat() {
        let status = makeStatus()
        let fingerprint = InstanceStatusFingerprint(status: status)

        XCTAssertTrue(
            InstanceHeartbeatWarningPolicy.shouldLog(
                status: status,
                previous: nil
            )
        )
        XCTAssertFalse(
            InstanceHeartbeatWarningPolicy.shouldLog(
                status: status,
                previous: fingerprint
            )
        )

        let laterHeartbeat = makeStatus(updatedAtValue: heartbeatDate.addingTimeInterval(0.4))
        XCTAssertTrue(
            InstanceHeartbeatWarningPolicy.shouldLog(
                status: laterHeartbeat,
                previous: fingerprint
            )
        )
    }

    func testWarningFingerprintIncludesLifecycleIdentityAndContent() {
        let original = makeStatus()
        let originalFingerprint = InstanceStatusFingerprint(status: original)

        let differentIntent = makeStatus(lifecycleIntentIDValue: UUID())
        let differentRuntime = makeStatus(runtimeEpochValue: UUID())
        let differentPhase = makeStatus(phase: .stopped)

        XCTAssertNotEqual(originalFingerprint, InstanceStatusFingerprint(status: differentIntent))
        XCTAssertNotEqual(originalFingerprint, InstanceStatusFingerprint(status: differentRuntime))
        XCTAssertNotEqual(originalFingerprint, InstanceStatusFingerprint(status: differentPhase))
    }

    private func makeStatus(
        phase: DevicePhase = .running,
        runtimeEpochValue: UUID? = nil,
        lifecycleIntentIDValue: UUID? = nil,
        updatedAtValue: Date = Date(timeIntervalSince1970: 1_800_000_000)
    ) -> InstanceStatusEnvelope {
        InstanceStatusEnvelope(
            id: deviceID,
            phase: phase,
            processID: 1234,
            runtimeEpoch: runtimeEpochValue ?? runtimeEpoch,
            updatedAt: updatedAtValue,
            message: "Running",
            lifecycleIntentID: lifecycleIntentIDValue ?? intentID,
            remoteObservation: RuntimeObservation(),
            adbSerial: "emulator-5556",
            frameFPS: 60,
            stopObservation: nil
        )
    }

    private final class PublishedDictionaryProbe: ObservableObject {
        @Published var values: [UUID: String] = [:]

        init(values: [UUID: String]) {
            self.values = values
        }
    }
}
