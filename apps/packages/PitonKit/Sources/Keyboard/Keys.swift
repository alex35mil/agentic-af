import Foundation

// Chords and key sequences. A chord is modifiers and one key, joined by `+` (`shift+command+k`): modifiers in any
// order and case when read, written in the order control, option, shift, command. A sequence is chords separated by
// spaces (`command+j u`). Keys are positions on a US layout, so a binding means the same physical key on any layout.
// The daemon checks the same grammar (`cli/src/config/model/keyboard.rs`).

/// A modifier key. Declared in the canonical order.
public enum Modifier: String, CaseIterable, Sendable, Hashable, Comparable {
    case control
    case option
    case shift
    case command

    public static func < (a: Modifier, b: Modifier) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }

    /// The menu symbol.
    public var symbol: String {
        switch self {
        case .control: "⌃"
        case .option: "⌥"
        case .shift: "⇧"
        case .command: "⌘"
        }
    }
}

/// A key, named by its position on a US layout.
public enum Key: String, CaseIterable, Sendable, Hashable {
    case a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r, s, t, u, v, w, x, y, z
    case digit0 = "0"
    case digit1 = "1"
    case digit2 = "2"
    case digit3 = "3"
    case digit4 = "4"
    case digit5 = "5"
    case digit6 = "6"
    case digit7 = "7"
    case digit8 = "8"
    case digit9 = "9"
    case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16, f17, f18, f19, f20
    case minus, equal
    case leftBracket = "left_bracket"
    case rightBracket = "right_bracket"
    case backslash, semicolon, quote, comma, period, slash, grave
    case `return`, tab, space, delete
    case forwardDelete = "forward_delete"
    case escape, up, down, left, right, home, end
    case pageUp = "page_up"
    case pageDown = "page_down"

    /// What the key types on a US layout without modifiers; nil for keys that type no character.
    public var usCharacter: Character? {
        switch self {
        case .a, .b, .c, .d, .e, .f, .g, .h, .i, .j, .k, .l, .m, .n, .o, .p, .q, .r, .s, .t, .u, .v, .w, .x, .y, .z,
            .digit0, .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7, .digit8, .digit9:
            Character(rawValue)
        case .minus: "-"
        case .equal: "="
        case .leftBracket: "["
        case .rightBracket: "]"
        case .backslash: "\\"
        case .semicolon: ";"
        case .quote: "'"
        case .comma: ","
        case .period: "."
        case .slash: "/"
        case .grave: "`"
        case .space: " "
        case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18,
            .f19, .f20, .return, .tab, .delete, .forwardDelete, .escape, .up, .down, .left, .right, .home, .end,
            .pageUp, .pageDown:
            nil
        }
    }

    /// The US key that types `character` (case ignored; shifted punctuation maps to its key). For recording where
    /// only the typed character is known (iOS).
    public init?(usCharacter character: Character) {
        let lowered = Character(character.lowercased())
        let shifted: [Character: Key] = [
            "!": .digit1, "@": .digit2, "#": .digit3, "$": .digit4, "%": .digit5, "^": .digit6, "&": .digit7,
            "*": .digit8, "(": .digit9, ")": .digit0, "_": .minus, "+": .equal, "{": .leftBracket,
            "}": .rightBracket, "|": .backslash, ":": .semicolon, "\"": .quote, "<": .comma, ">": .period,
            "?": .slash, "~": .grave,
        ]
        if let key = Key.allCases.first(where: { $0.usCharacter == lowered }) {
            self = key
        } else if let key = shifted[character] {
            self = key
        } else {
            return nil
        }
    }

    /// A function key: exempt from the rule that a key in a text context needs ⌘, ⌃, or ⌥.
    public var isFunctionKey: Bool {
        switch self {
        case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18,
            .f19, .f20:
            true
        case .a, .b, .c, .d, .e, .f, .g, .h, .i, .j, .k, .l, .m, .n, .o, .p, .q, .r, .s, .t, .u, .v, .w, .x, .y, .z,
            .digit0, .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7, .digit8, .digit9, .minus,
            .equal, .leftBracket, .rightBracket, .backslash, .semicolon, .quote, .comma, .period, .slash, .grave,
            .return, .tab, .space, .delete, .forwardDelete, .escape, .up, .down, .left, .right, .home, .end, .pageUp,
            .pageDown:
            false
        }
    }

    /// What a focused text field does with this key pressed without ⌘, ⌃, or ⌥ (⇧ when `shifted`); nil for a key a
    /// field leaves to the app: ↩ (a field's submit, or the prompt box's send), ⇥, and the function keys.
    public func fieldUse(shifted: Bool) -> FieldUse? {
        switch self {
        case .a, .b, .c, .d, .e, .f, .g, .h, .i, .j, .k, .l, .m, .n, .o, .p, .q, .r, .s, .t, .u, .v, .w, .x, .y, .z,
            .digit0, .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7, .digit8, .digit9, .minus,
            .equal, .leftBracket, .rightBracket, .backslash, .semicolon, .quote, .comma, .period, .slash, .grave,
            .space:
            .types
        case .delete, .forwardDelete: .edits
        // ⇧↩ breaks the prompt box's line.
        case .return: shifted ? .edits : nil
        case .up, .down, .left, .right, .home, .end, .pageUp, .pageDown: .moves
        case .escape: .dismisses
        case .tab, .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18,
            .f19, .f20:
            nil
        }
    }

    /// How the key is shown when the layout's own character isn't known, or for a key without one.
    public var symbol: String {
        switch self {
        case .return: "↩"
        case .tab: "⇥"
        case .space: "Space"
        case .delete: "⌫"
        case .forwardDelete: "⌦"
        case .escape: "⎋"
        case .up: "↑"
        case .down: "↓"
        case .left: "←"
        case .right: "→"
        case .home: "↖"
        case .end: "↘"
        case .pageUp: "⇞"
        case .pageDown: "⇟"
        case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18,
            .f19, .f20:
            rawValue.uppercased()
        case .a, .b, .c, .d, .e, .f, .g, .h, .i, .j, .k, .l, .m, .n, .o, .p, .q, .r, .s, .t, .u, .v, .w, .x, .y, .z,
            .digit0, .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7, .digit8, .digit9, .minus,
            .equal, .leftBracket, .rightBracket, .backslash, .semicolon, .quote, .comma, .period, .slash, .grave:
            String(usCharacter ?? " ").uppercased()
        }
    }
}

/// Why a chord's or sequence's text isn't one.
public enum ChordError: Error, Sendable, Equatable {
    case empty
    case unknownName(String)
    case repeatedModifier(Modifier)
    /// Only modifiers.
    case missingKey
    /// A key before a modifier, or a second key.
    case keyNotLast(String)
    case emptySequence
}

/// A set of modifiers and one key.
public struct KeyChord: Sendable, Hashable, CustomStringConvertible {
    public let modifiers: Set<Modifier>
    public let key: Key

    public init(_ key: Key, _ modifiers: Set<Modifier> = []) {
        self.key = key
        self.modifiers = modifiers
    }

    public init(parsing text: String) throws(ChordError) {
        if text.isEmpty { throw .empty }
        var modifiers: Set<Modifier> = []
        var key: Key?
        for part in text.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init) {
            if let key { throw .keyNotLast(key.rawValue) }
            if let modifier = Modifier(rawValue: part) {
                guard modifiers.insert(modifier).inserted else { throw .repeatedModifier(modifier) }
            } else if let found = Key(rawValue: part) {
                key = found
            } else {
                throw .unknownName(part)
            }
        }
        guard let key else { throw .missingKey }
        self.init(key, modifiers)
    }

    public var description: String {
        (modifiers.sorted().map(\.rawValue) + [key.rawValue]).joined(separator: "+")
    }

    /// Has ⌘, ⌃, or ⌥: it doesn't type (Shift only changes case).
    public var hasCommandModifier: Bool { !modifiers.isDisjoint(with: [.command, .control, .option]) }

    /// `⇧⌘K`, with `keySymbol` for the key (the layout's character on the Mac).
    public func display(keySymbol: String? = nil) -> String {
        modifiers.sorted().map(\.symbol).joined() + (keySymbol ?? key.symbol)
    }
}

/// Chords pressed one after another.
public struct KeySequence: Sendable, Hashable, CustomStringConvertible {
    public let chords: [KeyChord]

    public init(_ chords: [KeyChord]) {
        precondition(!chords.isEmpty, "A key sequence has at least one chord")
        self.chords = chords
    }

    public init(_ chord: KeyChord) {
        self.init([chord])
    }

    public init(parsing text: String) throws(ChordError) {
        var chords: [KeyChord] = []
        for part in text.split(whereSeparator: \.isWhitespace) {
            chords.append(try KeyChord(parsing: String(part)))
        }
        if chords.isEmpty { throw .emptySequence }
        self.init(chords)
    }

    public var description: String { chords.map(\.description).joined(separator: " ") }

    public var first: KeyChord { chords[0] }

    /// Whether this sequence starts with `prefix` and is longer.
    public func extends(_ prefix: [KeyChord]) -> Bool {
        chords.count > prefix.count && Array(chords.prefix(prefix.count)) == prefix
    }
}
