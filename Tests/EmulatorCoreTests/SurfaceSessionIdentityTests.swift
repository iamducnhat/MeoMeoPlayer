import Foundation
import XCTest
@testable import EmulatorCore

final class SurfaceSessionIdentityTests: XCTestCase {
    func testSurfaceServiceRetainsExactLaunchIdentityAcrossSerialization() throws {
        let session = RuntimeSession(deviceID: UUID(), processID: 123,
                                     consolePort: 5554, grpcPort: 8554,
                                     surfaceServiceName: "dev.meomeoplayer.surface.netsim-\(UUID())")
        let restored = try JSONDecoder().decode(RuntimeSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(restored, session)
        XCTAssertEqual(restored.surfaceServiceName, session.surfaceServiceName)
    }

    func testOldSessionDoesNotInventSurfaceService() throws {
        let session = RuntimeSession(deviceID: UUID(), processID: 123, consolePort: 5554, grpcPort: 8554)
        let data = try JSONEncoder().encode(session)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["surfaceServiceName"])
        let restored = try JSONDecoder().decode(RuntimeSession.self, from: data)
        XCTAssertNil(restored.surfaceServiceName)
    }
}
