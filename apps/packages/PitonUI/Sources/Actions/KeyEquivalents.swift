import PitonKit
import SwiftUI

#if os(macOS)
    import AppKit
    import Carbon.HIToolbox
#endif

/// Chords as SwiftUI shortcuts and as text, and pressed keys as chords. On the Mac a chord names a physical key: its
/// shortcut and its label use the character the current layout types there, so ⌘P is the same key on any layout. iOS
/// can't translate a layout, so there a chord uses its US character and the system's automatic remapping.
@MainActor
enum KeyEquivalents {
    static func shortcut(_ chord: KeyChord) -> KeyboardShortcut {
        #if os(macOS)
            // The layout's own character already: the system mustn't remap it again.
            KeyboardShortcut(equivalent(chord.key), modifiers: modifiers(chord), localization: .custom)
        #else
            KeyboardShortcut(equivalent(chord.key), modifiers: modifiers(chord), localization: .automatic)
        #endif
    }

    /// `⇧⌘P`, with the key as the current layout shows it on the Mac.
    static func display(_ chord: KeyChord) -> String {
        chord.display(keySymbol: character(chord.key).map { String($0).uppercased() })
    }

    /// `⌘J U`.
    static func display(_ sequence: KeySequence) -> String {
        sequence.chords.map(display).joined(separator: " ")
    }

    private static func modifiers(_ chord: KeyChord) -> SwiftUI.EventModifiers {
        var modifiers: SwiftUI.EventModifiers = []
        for modifier in chord.modifiers {
            switch modifier {
            case .control: modifiers.insert(.control)
            case .option: modifiers.insert(.option)
            case .shift: modifiers.insert(.shift)
            case .command: modifiers.insert(.command)
            }
        }
        return modifiers
    }

    /// Keys that type no character, by their SwiftUI constant.
    static let named: [(Key, KeyEquivalent)] = [
        (.return, .return), (.tab, .tab), (.space, .space), (.delete, .delete), (.forwardDelete, .deleteForward),
        (.escape, .escape), (.up, .upArrow), (.down, .downArrow), (.left, .leftArrow), (.right, .rightArrow),
        (.home, .home), (.end, .end), (.pageUp, .pageUp), (.pageDown, .pageDown),
    ]

    private static func equivalent(_ key: Key) -> KeyEquivalent {
        if let named = named.first(where: { $0.0 == key }) { return named.1 }
        #if os(macOS)
            // Function keys as the characters AppKit's key equivalents use for them.
            if key.isFunctionKey, let index = Key.functionKeys.firstIndex(of: key),
                let scalar = UnicodeScalar(NSF1FunctionKey + index)
            {
                return KeyEquivalent(Character(scalar))
            }
        #endif
        return KeyEquivalent(character(key) ?? key.usCharacter ?? " ")
    }

    /// The character `key` types: on the Mac the current layout's, elsewhere the US one; nil for named keys.
    private static func character(_ key: Key) -> Character? {
        guard key.usCharacter != nil, key != .space else { return nil }
        #if os(macOS)
            _ = KeyboardLayout.shared.revision
            return keyCodes[key].flatMap(KeyboardLayout.character(forKeyCode:)) ?? key.usCharacter
        #else
            return key.usCharacter
        #endif
    }

    #if os(macOS)
        /// Each key's virtual key code: its position on the keyboard (US ANSI names).
        static let keyCodes: [Key: UInt16] = [
            .a: 0, .s: 1, .d: 2, .f: 3, .h: 4, .g: 5, .z: 6, .x: 7, .c: 8, .v: 9, .b: 11, .q: 12, .w: 13, .e: 14,
            .r: 15, .y: 16, .t: 17, .digit1: 18, .digit2: 19, .digit3: 20, .digit4: 21, .digit6: 22, .digit5: 23,
            .equal: 24, .digit9: 25, .digit7: 26, .minus: 27, .digit8: 28, .digit0: 29, .rightBracket: 30, .o: 31,
            .u: 32, .leftBracket: 33, .i: 34, .p: 35, .return: 36, .l: 37, .j: 38, .quote: 39, .k: 40,
            .semicolon: 41, .backslash: 42, .comma: 43, .slash: 44, .n: 45, .m: 46, .period: 47, .tab: 48,
            .space: 49, .grave: 50, .delete: 51, .escape: 53, .home: 115, .pageUp: 116, .forwardDelete: 117,
            .end: 119, .pageDown: 121, .left: 123, .right: 124, .down: 125, .up: 126,
            .f1: 122, .f2: 120, .f3: 99, .f4: 118, .f5: 96, .f6: 97, .f7: 98, .f8: 100, .f9: 101, .f10: 109,
            .f11: 103, .f12: 111, .f13: 105, .f14: 107, .f15: 113, .f16: 106, .f17: 64, .f18: 79, .f19: 80, .f20: 90,
        ]

        static func key(code: UInt16) -> Key? {
            keyCodes.first { $0.value == code }?.key
        }

        /// A key event as a chord: its position and modifiers; nil for a key no chord names.
        static func chord(_ event: NSEvent) -> KeyChord? {
            guard let key = key(code: event.keyCode) else { return nil }
            let flags = event.modifierFlags
            var modifiers: Set<Modifier> = []
            if flags.contains(.control) { modifiers.insert(.control) }
            if flags.contains(.option) { modifiers.insert(.option) }
            if flags.contains(.shift) { modifiers.insert(.shift) }
            if flags.contains(.command) { modifiers.insert(.command) }
            return KeyChord(key, modifiers)
        }
    #endif
}

extension Key {
    /// `f1` through `f20`, in order.
    static var functionKeys: [Key] { allCases.filter(\.isFunctionKey) }
}

#if os(macOS)
    /// The current keyboard layout: `revision` changes when the user switches input source, so menus and labels that
    /// read it update.
    @MainActor
    @Observable
    final class KeyboardLayout {
        static let shared = KeyboardLayout()
        private(set) var revision = 0
        @ObservationIgnored private var observer: NSObjectProtocol?

        private init() {
            observer = DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.revision += 1 }
            }
        }

        /// What the key at `code` types on the current ASCII-capable layout, without modifiers.
        static func character(forKeyCode code: UInt16) -> Character? {
            guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
                let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
            else { return nil }
            let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
            var deadKeys: UInt32 = 0
            var length = 0
            var chars = [UniChar](repeating: 0, count: 4)
            let status = data.withUnsafeBytes { buffer -> OSStatus in
                guard let layout = buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return -1 }
                return UCKeyTranslate(
                    layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                    OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars)
            }
            guard status == noErr, length > 0 else { return nil }
            return String(utf16CodeUnits: chars, count: length).first
        }
    }
#endif
