import Foundation
import XCTest
@testable import OrbitApp

final class IMECompositionStateTests: XCTestCase {
    func testMarkedTextKeepsSelectionReplacementAndAttributes() throws {
        let markerKey = NSAttributedString.Key("imeProbe")
        let marked = NSAttributedString(
            string: "abc",
            attributes: [markerKey: "marked"]
        )
        var state = AndroidIMECompositionState()

        state.setMarkedText(
            marked,
            selectedRange: NSRange(location: 1, length: 1),
            replacementRange: NSRange(location: 8, length: 2)
        )

        XCTAssertTrue(state.isComposing)
        XCTAssertTrue(state.hasMarkedText)
        XCTAssertEqual(state.markedRange, NSRange(location: 0, length: 3))
        XCTAssertEqual(state.selectedRange, NSRange(location: 1, length: 1))
        XCTAssertEqual(state.replacementRange, NSRange(location: 8, length: 2))

        var actualRange = NSRange(location: NSNotFound, length: 0)
        let substring = try XCTUnwrap(
            state.attributedSubstring(
                forProposedRange: NSRange(location: 1, length: 4),
                actualRange: &actualRange
            )
        )
        XCTAssertEqual(substring.string, "bc")
        XCTAssertEqual(actualRange, NSRange(location: 1, length: 2))
        XCTAssertEqual(
            substring.attribute(markerKey, at: 0, effectiveRange: nil) as? String,
            "marked"
        )
    }

    func testInsertTextUsesExplicitReplacementAndUnmarkCannotDuplicate() {
        var state = AndroidIMECompositionState()
        state.setMarkedText(
            "ni",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: 4, length: 2)
        )

        let commit = state.insertText(
            NSString(string: "你"),
            replacementRange: NSRange(location: 3, length: 1)
        )
        XCTAssertEqual(commit?.text, "你")
        XCTAssertEqual(commit?.replacementRange, NSRange(location: 3, length: 1))
        XCTAssertFalse(state.hasMarkedText)
        XCTAssertFalse(state.isComposing)
        XCTAssertNil(state.unmarkText(), "insertText already completed this composition")
    }

    func testUnmarkCommitsPendingTextOnceAndCancelDiscardsPendingText() {
        var state = AndroidIMECompositionState()
        state.setMarkedText(
            "kana",
            selectedRange: NSRange(location: 4, length: 0),
            replacementRange: NSRange(location: 6, length: 0)
        )

        let commit = state.unmarkText()
        XCTAssertEqual(commit?.text, "kana")
        XCTAssertEqual(commit?.replacementRange, NSRange(location: 6, length: 0))
        XCTAssertNil(state.unmarkText(), "unmarkText must be one-shot")

        state.setMarkedText(
            "discard me",
            selectedRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: 0, length: 0)
        )
        state.cancel()
        XCTAssertFalse(state.hasMarkedText)
        XCTAssertFalse(state.isComposing)
        XCTAssertNil(state.unmarkText(), "focus/session cancellation must not commit")
    }

    func testRangesAreClampedAndOutOfBoundsSubstringFailsClosed() {
        var state = AndroidIMECompositionState()
        state.setMarkedText(
            "abc",
            selectedRange: NSRange(location: Int.max, length: Int.max),
            replacementRange: NSRange(location: Int.max, length: 1)
        )

        XCTAssertEqual(state.selectedRange, NSRange(location: 3, length: 0))
        XCTAssertEqual(state.replacementRange, NSRange(location: NSNotFound, length: 0))

        var actualRange = NSRange(location: 0, length: 0)
        XCTAssertNil(
            state.attributedSubstring(
                forProposedRange: NSRange(location: 4, length: 1),
                actualRange: &actualRange
            )
        )
        XCTAssertEqual(actualRange, NSRange(location: NSNotFound, length: 0))

        let empty = state.attributedSubstring(
            forProposedRange: NSRange(location: 3, length: 0),
            actualRange: &actualRange
        )
        XCTAssertEqual(empty?.string, "")
        XCTAssertEqual(actualRange, NSRange(location: 3, length: 0))
    }

    func testBlockedRecoveryAdmissionCancelsCompositionBeforeLateUnmark() {
        var state = AndroidIMECompositionState()
        state.setMarkedText(
            "stale",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: 2, length: 1)
        )

        XCTAssertFalse(
            AndroidTextInputAdmissionPolicy.admit(
                keyboardCapture: true,
                recoveryConsumed: true,
                composition: &state
            )
        )
        XCTAssertFalse(state.hasMarkedText)
        XCTAssertFalse(state.isComposing)
        XCTAssertNil(state.unmarkText(), "a blocked callback must not leave stale text for unmarkText")

        state.setMarkedText(
            "fresh",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: 0, length: 0)
        )
        XCTAssertTrue(
            AndroidTextInputAdmissionPolicy.admit(
                keyboardCapture: true,
                recoveryConsumed: false,
                composition: &state
            )
        )
        XCTAssertEqual(state.unmarkText()?.text, "fresh")
    }
}
