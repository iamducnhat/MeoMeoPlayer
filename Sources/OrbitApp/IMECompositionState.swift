import Foundation

/// Host-side state for the marked-text portion of NSTextInputClient.
///
/// The Android bridge currently accepts committed text only.  This model
/// therefore keeps AppKit's composition state locally and emits a commit from
/// insertText or from an unmark that still has pending text.  Once either path
/// clears the state, a later callback cannot commit the same text twice.
struct AndroidIMECompositionState: Equatable {
    struct Commit: Equatable {
        let text: String
        let replacementRange: NSRange
    }

    private(set) var markedText: NSAttributedString = NSAttributedString(string: "")
    private(set) var selectedRange = NSRange(location: NSNotFound, length: 0)
    private(set) var replacementRange = NSRange(location: NSNotFound, length: 0)
    private(set) var isComposing = false

    static func == (lhs: AndroidIMECompositionState, rhs: AndroidIMECompositionState) -> Bool {
        lhs.markedText.isEqual(to: rhs.markedText)
            && lhs.selectedRange == rhs.selectedRange
            && lhs.replacementRange == rhs.replacementRange
            && lhs.isComposing == rhs.isComposing
    }

    var hasMarkedText: Bool {
        markedText.length > 0
    }

    var markedRange: NSRange {
        guard hasMarkedText else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return NSRange(location: 0, length: markedText.length)
    }

    /// Replaces the local composition buffer with AppKit's latest marked text.
    /// The replacement range refers to the guest text document, whose contents
    /// are not available to the host.  Keep that range intact for the eventual
    /// commit instead of pretending the host can apply it locally.
    mutating func setMarkedText(
        _ value: Any,
        selectedRange: NSRange,
        replacementRange: NSRange
    ) {
        markedText = Self.attributedString(from: value)
        self.selectedRange = Self.clampSelectedRange(selectedRange, to: markedText.length)
        self.replacementRange = Self.validReplacementRange(replacementRange)
        isComposing = true
    }

    /// Commits a completed composition exactly once.  A missing replacement
    /// range uses the range supplied by the current marked-text update when it
    /// is available; the bridge still receives only text because it has no
    /// guest composition/replacement protocol.
    mutating func insertText(_ value: Any, replacementRange: NSRange) -> Commit? {
        let text = Self.attributedString(from: value).string
        let range = Self.validReplacementRange(replacementRange)
        let effectiveRange = range.location == NSNotFound ? self.replacementRange : range
        clear()
        guard !text.isEmpty else { return nil }
        return Commit(text: text, replacementRange: effectiveRange)
    }

    /// Ends the marked state.  If AppKit ends a still-pending composition
    /// without first calling insertText, accept that text as a normal commit;
    /// a later unmark callback after insertText sees an empty state and cannot
    /// commit the same text twice.
    mutating func unmarkText() -> Commit? {
        let text = markedText.string
        let range = replacementRange
        clear()
        guard !text.isEmpty else { return nil }
        return Commit(text: text, replacementRange: range)
    }

    /// Clears marked text on focus loss, input-route changes, and session
    /// replacement without sending text to a new or unrelated guest session.
    mutating func cancel() {
        clear()
    }

    func attributedSubstring(
        forProposedRange proposedRange: NSRange,
        actualRange: NSRangePointer?
    ) -> NSAttributedString? {
        guard hasMarkedText,
              proposedRange.location != NSNotFound,
              proposedRange.location >= 0,
              proposedRange.length >= 0
        else {
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return nil
        }

        let length = markedText.length
        guard proposedRange.location <= length else {
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return nil
        }
        let end: Int
        if proposedRange.length > Int.max - proposedRange.location {
            end = Int.max
        } else {
            end = proposedRange.location + proposedRange.length
        }
        let intersection = NSRange(
            location: proposedRange.location,
            length: max(0, min(end, length) - proposedRange.location)
        )
        actualRange?.pointee = intersection
        return markedText.attributedSubstring(from: intersection)
    }

    private mutating func clear() {
        markedText = NSAttributedString(string: "")
        selectedRange = NSRange(location: NSNotFound, length: 0)
        replacementRange = NSRange(location: NSNotFound, length: 0)
        isComposing = false
    }

    private static func attributedString(from value: Any) -> NSAttributedString {
        if let attributed = value as? NSAttributedString {
            return attributed.copy() as? NSAttributedString ?? attributed
        }
        if let string = value as? String {
            return NSAttributedString(string: string)
        }
        if let string = value as? NSString {
            return NSAttributedString(string: string as String)
        }
        return NSAttributedString(string: "")
    }

    private static func clampSelectedRange(_ range: NSRange, to length: Int) -> NSRange {
        guard range.location != NSNotFound else {
            return NSRange(location: length, length: 0)
        }
        let location = min(max(0, range.location), length)
        let available = length - location
        let selectedLength = min(max(0, range.length), available)
        return NSRange(location: location, length: selectedLength)
    }

    private static func validReplacementRange(_ range: NSRange) -> NSRange {
        guard range.location != NSNotFound,
              range.location >= 0,
              range.length >= 0,
              range.length <= Int.max - range.location
        else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return range
    }
}
