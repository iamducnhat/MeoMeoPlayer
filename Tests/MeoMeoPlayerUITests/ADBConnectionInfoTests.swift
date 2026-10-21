import XCTest
@testable import OrbitApp

final class ADBConnectionInfoTests: XCTestCase {
    func testPrivateEndpointUsesSerialAndDoesNotSuggestAdbConnect() throws {
        let details = ADBConnectionInfo(
            adbExecutable: "/Applications/MeoMeoPlayer.app/Contents/Resources/platform-tools/adb",
            port: 5_049,
            serial: "emulator-5598"
        )

        XCTAssertEqual(details.endpoint, "127.0.0.1:5049")
        XCTAssertEqual(
            details.shellCommand,
            "'/Applications/MeoMeoPlayer.app/Contents/Resources/platform-tools/adb' '-H' '127.0.0.1' '-P' '5049' '-s' 'emulator-5598' 'shell'"
        )
        XCTAssertEqual(
            details.devicesCommand,
            "'/Applications/MeoMeoPlayer.app/Contents/Resources/platform-tools/adb' '-H' '127.0.0.1' '-P' '5049' 'devices' '-l'"
        )
        XCTAssertFalse(details.shellCommand!.contains("connect"))
    }

    func testShellQuotingPreservesSpacesQuotesAndShellSyntax() throws {
        let details = ADBConnectionInfo(
            adbExecutable: "/tmp/ADB Tools/adb's",
            host: "127.0.0.1",
            port: 5_050,
            serial: "serial;$(touch /tmp/nope)"
        )

        XCTAssertEqual(
            details.shellCommand(arguments: ["shell", "echo", "a b", "it's $HOME"])!,
            "'/tmp/ADB Tools/adb'\\''s' '-H' '127.0.0.1' '-P' '5050' '-s' 'serial;$(touch /tmp/nope)' 'shell' 'echo' 'a b' 'it'\\''s $HOME'"
        )
    }

    func testOfflineDetailsDoNotEmitACommand() {
        let details = ADBConnectionInfo(port: nil, serial: "")

        XCTAssertFalse(details.hasEndpoint)
        XCTAssertEqual(details.endpoint, "Not available")
        XCTAssertNil(details.shellCommand)
        XCTAssertEqual(details.serverDescription, "Private server is not allocated")
    }
}
