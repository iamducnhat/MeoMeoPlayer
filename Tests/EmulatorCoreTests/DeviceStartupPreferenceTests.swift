import Foundation
import XCTest
@testable import EmulatorCore

final class DeviceStartupPreferenceTests: XCTestCase {
    func testExistingSnapshotPreferenceSurvivesCompactNewDeviceDefault() throws {
        let compact = DeviceConfiguration()
        XCTAssertFalse(compact.quickBoot)
        var existing = compact
        existing.quickBoot = true
        let persisted = try JSONEncoder().encode(existing)
        let restored = try JSONDecoder().decode(DeviceConfiguration.self, from: persisted)
        XCTAssertTrue(restored.quickBoot)
        XCTAssertEqual(restored, existing)
    }
}
