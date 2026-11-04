import XCTest
@testable import EmulatorPlatform

final class RuntimeConsoleTests: XCTestCase {
    func testParsesTheObservedSDKSnapshotTable() {
        let response = """
        List of snapshots present on all disks:
        ID        TAG                 VM SIZE                DATE       VM CLOCK
        --        verification            71M 2026-10-15 15:09:15   00:12:05.574
        2         second-checkpoint        72M 2026-10-15 15:09:16   00:12:06.574
        OK
        """
        XCTAssertEqual(AndroidRuntime.parseSnapshotNames(response), ["verification", "second-checkpoint"])
    }
    func testEmptyAndFailedConsoleListingsHaveNoNames() {
        XCTAssertEqual(AndroidRuntime.parseSnapshotNames("There is no snapshot available.\r\nOK\r\n"), [])
        XCTAssertEqual(AndroidRuntime.parseSnapshotNames("KO: missing sub-command\r\n"), [])
    }
}
