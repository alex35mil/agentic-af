import PitonKit
import SwiftUI

/// A shortcut's keys as keycaps: each chord a cap (`⌘` `K`), a sequence's chords one after another. Uses the keymap's
/// display names, so on the Mac a key shows what the current layout types there.
struct PitonKeycap: View {
    let sequence: KeySequence
    @Environment(\.theme) private var theme

    init(_ sequence: KeySequence) {
        self.sequence = sequence
    }

    init(_ chord: KeyChord) {
        sequence = KeySequence(chord)
    }

    var body: some View {
        HStack(spacing: theme.space.xs) {
            ForEach(Array(sequence.chords.enumerated()), id: \.offset) { _, chord in
                HStack(spacing: 2) {
                    ForEach(Array(Self.caps(chord).enumerated()), id: \.offset) { _, cap in
                        Text(cap)
                            .font(theme.typography.data(.caption))
                            .foregroundStyle(theme.color("keycap.text.color"))
                            .frame(minWidth: theme.typography.sizes[.caption].map { $0 * 1.4 })
                            .padding(.horizontal, theme.length("keycap.padding.horizontal"))
                            .padding(.vertical, 1)
                            .pitonShape(
                                .s, fill: theme.color("keycap.background"),
                                border: theme.color("keycap.border.color"))
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(KeyEquivalents.display(sequence))
    }

    /// A chord's caps: each modifier, then the key.
    @MainActor
    private static func caps(_ chord: KeyChord) -> [String] {
        let display = KeyEquivalents.display(chord)
        let modifiers = chord.modifiers.sorted().map(\.symbol)
        let key = String(display.dropFirst(modifiers.joined().count))
        return modifiers + [key]
    }
}

/// An action's current shortcut on a focus path, as keycaps: the first one the keymap gives it there, so it follows a
/// rebinding. Nothing when the action has no shortcut there.
struct PitonActionKeycap: View {
    let action: AppAction
    let path: [KeymapContext]
    @Environment(ActionHandler.self) private var handler

    var body: some View {
        if let binding = handler.keymap.sequences(for: action, on: path).first {
            PitonKeycap(binding.sequence)
        }
    }
}
