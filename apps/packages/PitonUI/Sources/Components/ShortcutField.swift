import PitonKit
import SwiftUI

/// What a shortcut field shows.
enum ShortcutFieldContent: Equatable {
    /// A shortcut: its keys as keycaps.
    case keys(KeySequence)
    /// Recording: the chords typed so far (none yet: a prompt).
    case recording([KeyChord])
    /// The empty field that adds one.
    case add
}

/// A shortcut as a field you click and type into, like System Settings' recorder: the keys as keycaps, the field's
/// focus ring while it records, × to clear it, and a warning when the keymap doesn't bind it as written. The recording
/// itself (taking the keys, the pause that ends a sequence) is its owner's: the field shows the state and reports
/// clicks. Settings > Keyboard is made of these.
struct PitonShortcutField: View {
    let content: ShortcutFieldContent
    /// The context, when it's narrower than the action's.
    var detail: String?
    var warning: String?
    let record: () -> Void
    var clear: (() -> Void)?
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: theme.space.xs) {
            Button(action: record) {
                HStack(spacing: theme.space.s) {
                    keys
                    if let detail {
                        Text(detail).font(theme.typography.data(.caption)).foregroundStyle(theme.secondary)
                    }
                    if let warning, !recording {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(theme.warning.fg).help(warning)
                    }
                }
                .frame(minWidth: 90, alignment: .leading)
                .fieldSurface(focused: recording)
                .opacity(content == .add ? 0.7 : 1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(recording ? "Type the new keys; Esc cancels, ⌫ removes" : "Click, then type the new keys")
            if let clear, !recording {
                Button("Remove", systemImage: "xmark.circle.fill", action: clear)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(theme.dim)
                    .help("Remove this shortcut")
            }
        }
    }

    private var recording: Bool {
        if case .recording = content { true } else { false }
    }

    @ViewBuilder private var keys: some View {
        switch content {
        case .keys(let sequence):
            PitonKeycap(sequence)
        case .recording(let chords) where chords.isEmpty:
            Text("Type shortcut…").font(theme.typography.data(.callout)).foregroundStyle(theme.accent.fg)
        case .recording(let chords):
            HStack(spacing: theme.space.xs) {
                PitonKeycap(KeySequence(chords))
                Text("…").foregroundStyle(theme.accent.fg)
            }
        case .add:
            Text("Add shortcut").font(theme.typography.data(.callout)).foregroundStyle(theme.dim)
        }
    }
}
