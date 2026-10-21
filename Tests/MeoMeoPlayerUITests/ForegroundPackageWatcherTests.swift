import XCTest
@testable import OrbitApp

@MainActor
final class ForegroundPackageWatcherTests: XCTestCase {
    func testDumpsysPrefersResumedActivityOverEarlierPackageMention() {
        let identity = ForegroundPackageWatcher.parse("""
        Activities=[ActivityRecord{0x1 com.android.systemui/.StatusBar}]
          mResumedActivity: ActivityRecord{0x2 com.garena.game.kgvn/.MainActivity}
        """)

        XCTAssertEqual(identity?.package, "com.garena.game.kgvn")
        XCTAssertEqual(identity?.component, "com.garena.game.kgvn/com.garena.game.kgvn.MainActivity")
    }

    func testEventLineAcceptsFullyQualifiedComponent() {
        let identity = ForegroundPackageWatcher.parse(
            "wm_resume_activity: [0,0,com.example.game/com.example.game.PlayActivity]"
        )

        XCTAssertEqual(identity?.package, "com.example.game")
        XCTAssertEqual(identity?.component, "com.example.game/com.example.game.PlayActivity")
    }

    func testUnrelatedOutputDoesNotInventForegroundPackage() {
        XCTAssertNil(ForegroundPackageWatcher.parse("display ready; no activity identity"))
    }
}
