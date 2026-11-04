import XCTest
import EmulatorPlatform
@testable import OrbitApp

final class AndroidInputKeyPolicyTests: XCTestCase {
    func testNumericGuestKeyKeepsEvdevDefaultAndSupportsExplicitMacWireType() throws {
        let defaultRoute = try XCTUnwrap(AndroidInputKeyPolicy.numericGuestKey("30"))
        XCTAssertEqual(defaultRoute, AndroidGuestKeyCode(code: 30, codeType: .evdev))

        let macRoute = try XCTUnwrap(
            AndroidInputKeyPolicy.numericGuestKey("59", codeType: .mac)
        )
        XCTAssertEqual(macRoute, AndroidGuestKeyCode(code: 59, codeType: .mac))
        XCTAssertNil(AndroidInputKeyPolicy.numericGuestKey("left"))
        XCTAssertNil(AndroidInputKeyPolicy.numericGuestKey("256"))
    }

    func testUnicodeTextPolicyAcceptsCombiningCJKEmojiAndVariationScalars() {
        let accepted = [
            "ascii",
            "é",                // NFC Latin-1
            "Chào",             // Vietnamese text
            "e\u{0301}",       // combining acute accent
            "\u{F900}",        // CJK Compatibility Ideograph
            "\u{1F600}",       // supplementary-plane emoji
            "☝️",               // emoji plus variation selector
            "👨‍👩‍👧‍👦"          // emoji joined by ZWJ format scalars
        ]

        for value in accepted {
            XCTAssertTrue(
                AndroidInputKeyPolicy.acceptsText(value),
                "Expected text path for \(value.debugDescription)"
            )
        }
    }

    func testUnicodeTextPolicyRejectsControlsDELAndAppKitKeyConstants() {
        let rejected = [
            "\u{0001}",
            "\n",
            "\u{007F}",
            "\u{F700}",
            "\u{F8FF}",
            "a\u{007F}"
        ]

        for value in rejected {
            XCTAssertFalse(
                AndroidInputKeyPolicy.acceptsText(value),
                "Expected non-text path for \(value.debugDescription)"
            )
        }
    }

    func testRejectedChordKeyStillReleasesTheSameTypedModifier() {
        var ledger = AndroidKeyDeliveryLedger()
        var delivered: [(AndroidKeyDeliveryLedger.Command, AndroidKeyDeliveryLedger.Phase)] = []
        var pressed: [(Int, KeyCodeType)] = []

        let accepted = AndroidKeyChordDispatch.send(
            modifier: 59,
            key: 8,
            codeType: .mac,
            ledger: &ledger,
            sendPhysical: { command, phase in
                delivered.append((command, phase))
                return true
            },
            sendPress: { code, codeType in
                pressed.append((code, codeType))
                return false
            }
        )

        XCTAssertFalse(accepted)
        XCTAssertEqual(pressed.map(\.0), [8])
        XCTAssertEqual(pressed.map(\.1), [.mac])
        XCTAssertEqual(
            delivered.map(\.0),
            [
                .physical(code: 59, codeType: KeyCodeType.mac.rawValue),
                .physical(code: 59, codeType: KeyCodeType.mac.rawValue)
            ]
        )
        XCTAssertEqual(delivered.map(\.1), [.down, .up])
        XCTAssertTrue(ledger.held.isEmpty)
        XCTAssertTrue(ledger.uncertain.isEmpty)
    }

    func testCaptureEscapeLedgerPairsConsumedKeyDownWithOneKeyUp() {
        var ledger = AndroidCaptureEscapeKeyUpLedger()

        ledger.markCaptureEscape()
        XCTAssertTrue(ledger.hasPendingEscapeKeyUp)
        XCTAssertFalse(ledger.consumeIfPending(keyCode: 49))
        XCTAssertTrue(ledger.hasPendingEscapeKeyUp)
        XCTAssertTrue(ledger.consumeIfPending(keyCode: AndroidCaptureEscapeKeyUpLedger.escapeKeyCode))
        XCTAssertFalse(ledger.hasPendingEscapeKeyUp)
        XCTAssertFalse(ledger.consumeIfPending(keyCode: AndroidCaptureEscapeKeyUpLedger.escapeKeyCode))

        ledger.markCaptureEscape()
        ledger.reset()
        XCTAssertFalse(ledger.consumeIfPending(keyCode: AndroidCaptureEscapeKeyUpLedger.escapeKeyCode))
    }
}
