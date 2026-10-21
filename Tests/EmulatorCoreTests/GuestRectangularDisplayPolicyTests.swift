import XCTest
@testable import EmulatorPlatform

final class GuestRectangularDisplayPolicyTests: XCTestCase {
    func testMigrationSelectsOnlyEnabledEmulatorHardwareSkins() {
        let overlays = """
        android
        [x] com.android.internal.ranchu.commonoverlay
        [x] com.android.internal.emulation.pixel_5
        [ ] com.android.internal.emulation.pixel_8
        [x] com.android.systemui:neutral
        [x] com.android.systemui:accent
        [x] com.android.systemui:dynamic
        com.android.systemui
        [x] com.android.systemui.emulation.pixel_5
        [x] com.android.systemui.auto_generated_rro_vendor__
        """
        XCTAssertEqual(GuestRectangularDisplayPolicy.enabledDeviceSkinOverlays(in: overlays), [
            "com.android.internal.emulation.pixel_5",
            "com.android.systemui.emulation.pixel_5"
        ])
    }

    func testMalformedOrUnrelatedOverlayNamesCannotBecomeCommands() {
        let overlays = """
        android
        [x] com.android.internal.emulation.pixel_5;anything
        [x] com.android.internal.emulation.pixel_5/suffix
        [x] com.android.internal.emulation.pixel_
        [x] org.example.com.android.internal.emulation.pixel_5
        [x] com.android.internal.emulation.pixel_5 extra
        """
        XCTAssertEqual(GuestRectangularDisplayPolicy.enabledDeviceSkinOverlays(in: overlays), [])
    }
}
