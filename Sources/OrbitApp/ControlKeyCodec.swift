import AppKit
import Foundation

/// Canonical names shared by the profile editor and the player input surface.
///
/// A recorded key is a physical keyboard trigger, so it must not depend on
/// the current keyboard layout or on the glyph that AppKit happens to expose
/// for an arrow, function, or editing key.  Printable keys keep their
/// layout-independent `charactersIgnoringModifiers` value; named keys use
/// the stable names consumed by the Android bridge.
enum MeoControlKeyCodec {
    private static let namedKeyCodes: [UInt16: String] = [
        36: "return",
        48: "tab",
        49: "space",
        51: "backspace",
        53: "escape",
        71: "clear",
        72: "enter",
        76: "enter",
        115: "home",
        116: "pageup",
        117: "deleteforward",
        119: "end",
        121: "pagedown",
        123: "left",
        124: "right",
        125: "down",
        126: "up",
        114: "help",
        122: "f1",
        120: "f2",
        99: "f3",
        118: "f4",
        96: "f5",
        97: "f6",
        98: "f7",
        100: "f8",
        101: "f9",
        109: "f10",
        103: "f11",
        111: "f12",
        105: "f13",
        107: "f14",
        113: "f15",
        106: "f16",
        64: "f17",
        79: "f18",
        80: "f19",
        90: "f20"
    ]

    private static let aliases: [String: String] = [
        "↩": "return", "enter": "return", "⏎": "return",
        "⇥": "tab", "\t": "tab",
        " ": "space", "␠": "space",
        "⎋": "escape", "esc": "escape",
        "⌫": "backspace", "delete": "backspace",
        "⌦": "deleteforward", "forwarddelete": "deleteforward",
        "←": "left", "→": "right", "↑": "up", "↓": "down",
        "pgup": "pageup", "pgdn": "pagedown",
        "page-up": "pageup", "page-down": "pagedown",
        "del": "backspace"
    ]

    static func normalized(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        if let alias = aliases[lower] { return alias }
        return lower
    }

    static func isValid(_ value: String) -> Bool {
        let normalized = normalized(value)
        guard !normalized.isEmpty, normalized.count <= 64 else { return false }
        guard !normalized.contains("command"),
              !normalized.contains("cmd"),
              !normalized.contains("⌘") else { return false }
        // A named key is represented by a short ASCII token. A printable
        // trigger may be one Unicode scalar, which preserves non-US layouts.
        if normalized.count == 1 { return true }
        return normalized.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    static func eventKey(for event: NSEvent) -> String {
        if let named = namedKeyCodes[event.keyCode] { return named }
        let raw = event.charactersIgnoringModifiers ?? event.characters ?? ""
        guard let scalar = raw.unicodeScalars.first else { return "" }
        if CharacterSet.controlCharacters.contains(scalar) { return "" }
        return raw.lowercased()
    }

    static func displayName(for event: NSEvent) -> String {
        if let named = namedKeyCodes[event.keyCode] { return named }
        return eventKey(for: event)
    }

    static func namedKey(for keyCode: UInt16) -> String? {
        namedKeyCodes[keyCode]
    }
}
