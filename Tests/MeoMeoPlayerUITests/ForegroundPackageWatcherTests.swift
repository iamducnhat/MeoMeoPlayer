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

    func testAndroid16SetResumedActivityEventAcceptsPackageComponent() {
        let identity = ForegroundPackageWatcher.parse(
            "I/wm_set_resumed_activity( 710): [0,dev.meomeoplayer.touchreceiptprobe/.MainActivity,realStartActivityLocked - onActivityStateChanged]"
        )

        XCTAssertEqual(identity?.package, "dev.meomeoplayer.touchreceiptprobe")
        XCTAssertEqual(
            identity?.component,
            "dev.meomeoplayer.touchreceiptprobe/dev.meomeoplayer.touchreceiptprobe.MainActivity"
        )
    }

    func testUnrelatedOutputDoesNotInventForegroundPackage() {
        XCTAssertNil(ForegroundPackageWatcher.parse("display ready; no activity identity"))
    }

    func testUnparsableObservationClearsPreviouslyPublishedIdentity() {
        let watcher = ForegroundPackageWatcher()
        watcher.apply((package: "com.example.game", component: "com.example.game/com.example.game.MainActivity"))
        XCTAssertEqual(watcher.packageIdentifier, "com.example.game")

        watcher.apply(nil)

        XCTAssertNil(watcher.packageIdentifier)
        XCTAssertNil(watcher.componentIdentifier)
    }

    func testStopClearsIdentityBeforeReplacementSession() {
        let watcher = ForegroundPackageWatcher()
        watcher.apply((package: "com.example.game", component: "com.example.game/com.example.game.MainActivity"))

        watcher.stop()

        XCTAssertNil(watcher.packageIdentifier)
        XCTAssertNil(watcher.componentIdentifier)
        XCTAssertEqual(watcher.status, "")
    }

    func testOldCallbackCannotPublishAfterNewTrackingGeneration() {
        let watcher = ForegroundPackageWatcher()
        let oldEpoch = UUID()
        let oldToken = watcher.beginTracking(for: oldEpoch)
        watcher.applyIfCurrent(
            (package: "com.example.old", component: "com.example.old/com.example.old.MainActivity"),
            token: oldToken,
            expectedEpoch: oldEpoch
        )
        XCTAssertEqual(watcher.packageIdentifier, "com.example.old")

        watcher.stop()
        let newEpoch = UUID()
        let newToken = watcher.beginTracking(for: newEpoch)

        XCTAssertFalse(watcher.acceptsTracking(token: oldToken, expectedEpoch: oldEpoch))
        watcher.applyIfCurrent(
            (package: "com.example.old", component: "com.example.old/com.example.old.MainActivity"),
            token: oldToken,
            expectedEpoch: oldEpoch
        )
        XCTAssertNil(watcher.packageIdentifier)

        XCTAssertTrue(watcher.acceptsTracking(token: newToken, expectedEpoch: newEpoch))
        watcher.applyIfCurrent(
            (package: "com.example.new", component: "com.example.new/com.example.new.MainActivity"),
            token: newToken,
            expectedEpoch: newEpoch
        )
        XCTAssertEqual(watcher.packageIdentifier, "com.example.new")
    }

    func testInterleavedEventStreamIgnoresUnrelatedLinesAndClearsMalformedResume() {
        let watcher = ForegroundPackageWatcher()
        let epoch = UUID()
        let token = watcher.beginTracking(for: epoch)

        watcher.consume(
            Data(
                """
                I/wm_resume_activity( 123): [0,0,com.example.game/.MainActivity]
                I/boot_progress_start( 123): 0
                """.utf8
            ),
            token: token,
            expectedEpoch: epoch
        )

        XCTAssertEqual(watcher.packageIdentifier, "com.example.game")
        XCTAssertEqual(
            watcher.componentIdentifier,
            "com.example.game/com.example.game.MainActivity"
        )

        watcher.consume(
            Data("I/wm_resume_activity( 123): [0,0,not-a-component]\n".utf8),
            token: token,
            expectedEpoch: epoch
        )

        XCTAssertNil(watcher.packageIdentifier)
        XCTAssertNil(watcher.componentIdentifier)
    }

    func testAndroid16SetResumedActivityStreamUpdatesAndUnrelatedLinesRetainIdentity() {
        let watcher = ForegroundPackageWatcher()
        let epoch = UUID()
        let token = watcher.beginTracking(for: epoch)

        watcher.consume(
            Data(
                "I/wm_set_resumed_activity( 710): [0,dev.meomeoplayer.home/.MainActivity,realStartActivityLocked - onActivityStateChanged]\n".utf8
            ),
            token: token,
            expectedEpoch: epoch
        )
        XCTAssertEqual(watcher.packageIdentifier, "dev.meomeoplayer.home")

        watcher.consume(
            Data("I/boot_progress_start( 710): 0\n".utf8),
            token: token,
            expectedEpoch: epoch
        )
        XCTAssertEqual(watcher.packageIdentifier, "dev.meomeoplayer.home")

        watcher.consume(
            Data("I/wm_set_resumed_activity( 710): [0,not-a-component,reason]\n".utf8),
            token: token,
            expectedEpoch: epoch
        )
        XCTAssertNil(watcher.packageIdentifier)
        XCTAssertNil(watcher.componentIdentifier)
    }
}
