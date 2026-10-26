import EmulatorCore
@testable import EmulatorPlatform
import XCTest

final class AndroidRuntimeInputDevicePolicyTests: XCTestCase {
    func testProductionManagedLaunchStaysUnchangedByDefault() {
        XCTAssertEqual(
            AndroidRuntimeInputDevicePolicy.launchArguments(
                isManagedDistribution: true,
                environment: [:]
            ),
            []
        )
    }

    func testQASelectorCannotEnablePolicyForAnUnmanagedDistribution() {
        XCTAssertEqual(
            AndroidRuntimeInputDevicePolicy.launchArguments(
                isManagedDistribution: false,
                environment: [
                    AndroidRuntimeInputDevicePolicy.environmentKey:
                        AndroidRuntimeInputDevicePolicy.enabledValue
                ]
            ),
            []
        )
    }

    func testManagedQAArgumentsEnablePointerAndPreserveAllMultitouchDevices() {
        let arguments = AndroidRuntimeInputDevicePolicy.launchArguments(
            isManagedDistribution: true,
            environment: [
                AndroidRuntimeInputDevicePolicy.environmentKey:
                    AndroidRuntimeInputDevicePolicy.enabledValue
            ]
        )

        XCTAssertEqual(
            Array(arguments.prefix(2)),
            ["-feature", AndroidRuntimeInputDevicePolicy.featureOverride]
        )
        XCTAssertEqual(arguments[2], "-qemu")
        XCTAssertFalse(arguments.dropFirst(3).contains("-feature"))

        let qemuArguments = Array(arguments.dropFirst(3))
        XCTAssertEqual(qemuArguments.count, 22)
        XCTAssertEqual(
            stride(from: 0, to: qemuArguments.count, by: 2).map {
                qemuArguments[$0]
            },
            Array(repeating: "-device", count: 11)
        )
        XCTAssertEqual(
            stride(from: 1, to: qemuArguments.count, by: 2).map {
                qemuArguments[$0]
            },
            AndroidRuntimeInputDevicePolicy.multiTouchDeviceNames
        )
    }

    func testVerifiedExplicitContractEnablesMixedInputWithoutQASelector() {
        let arguments = AndroidRuntimeInputDevicePolicy.launchArguments(
            contract: .explicitMixedInputV1,
            isManagedDistribution: true,
            environment: [:]
        )

        XCTAssertEqual(arguments.first, "-feature")
        XCTAssertEqual(arguments.dropFirst().first, AndroidRuntimeInputDevicePolicy.featureOverride)
        XCTAssertEqual(arguments.dropFirst(2).first, "-qemu")
        XCTAssertEqual(
            arguments.dropFirst(3).filter { $0 == "-device" }.count,
            11
        )
        XCTAssertEqual(
            arguments.dropFirst(3).filter { $0.hasPrefix("virtio_input_multi_touch_pci_") }.count,
            11
        )
    }

    func testVerifiedNativeContractLeavesTouchDeviceOwnershipToEngine() {
        let arguments = AndroidRuntimeInputDevicePolicy.launchArguments(
            contract: .nativeMixedInputV1,
            isManagedDistribution: true,
            environment: [:]
        )

        XCTAssertEqual(
            arguments,
            ["-feature", AndroidRuntimeInputDevicePolicy.featureOverride, "-qemu"]
        )
    }

    func testVerifiedContractCannotEnableUnmanagedDistribution() {
        XCTAssertEqual(
            AndroidRuntimeInputDevicePolicy.launchArguments(
                contract: .explicitMixedInputV1,
                isManagedDistribution: false,
                environment: [:]
            ),
            []
        )
    }

    func testNearMissSelectorDoesNotEnablePolicy() {
        for value in ["", "0", "true", "1 "] {
            XCTAssertEqual(
                AndroidRuntimeInputDevicePolicy.launchArguments(
                    isManagedDistribution: true,
                    environment: [
                        AndroidRuntimeInputDevicePolicy.environmentKey: value
                    ]
                ),
                [],
                "Unexpectedly enabled input A/B for selector value \(value.debugDescription)"
            )
        }
    }
}
