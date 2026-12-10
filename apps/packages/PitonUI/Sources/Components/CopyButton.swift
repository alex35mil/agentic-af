import SwiftUI

/// A small, faint copy symbol (`square.on.square` at the label size, fainter than the dim color) that puts `text` on the
/// pasteboard, then shows a check for the toast's duration: a code block's, a message's. A `.glyph` button: its hit room
/// is an icon button's square around the symbol. `edges` are the sides where that room reaches past the layout, so the
/// symbol itself, not its room, lines up with the edge it sits at (`glyphEdge`, for this symbol's size).
///
/// `look` says how the symbol is drawn: `.faint`, as above, or `.control`, a glyph button like the others beside it
/// (a bar's, the quiet role's color at the surrounding font's size).
///
/// `reveal` says when it shows: `.always`, or `.onHover`, hidden until the pointer is over what it belongs to (the
/// `copyHover` environment value that view sets) or over the button. Touch has no hover, so it always shows there.
struct PitonCopyButton: View {
    enum Look {
        /// Small and fainter than the dim color: out of the way in content (a message, a code block).
        case faint
        /// The quiet glyph button's own look, matching the controls beside it (the Inspector's bar).
        case control
    }

    enum Reveal {
        case always, onHover
    }

    let label: String
    let edges: Edge.Set
    var look: Look
    var reveal: Reveal
    /// Bumped when what it copies was copied another way (a key): it shows its check then too.
    var copiedElsewhere = 0
    let text: () -> String
    @State private var copied = false
    @State private var hovered = false
    @Environment(\.theme) private var theme
    @Environment(\.copyHover) private var owner

    init(
        _ label: String = "Copy", look: Look, edges: Edge.Set = [], reveal: Reveal = .always,
        copiedElsewhere: Int = 0, text: @escaping () -> String
    ) {
        self.label = label
        self.edges = edges
        self.look = look
        self.reveal = reveal
        self.copiedElsewhere = copiedElsewhere
        self.text = text
    }

    var body: some View {
        Button {
            Pasteboard.copy(text())
            copied = true
        } label: {
            symbol
        }
        .buttonStyle(PitonButton(.glyph, role: copied ? .success : .quiet))
        .help(copied ? "Copied" : label)
        .fixedSize()
        .glyphEdge(edges, glyph: glyph)
        .onHover { hovered = $0 }
        .opacity(shown ? 1 : 0)
        .accessibilityHidden(!shown)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(theme.number("toast.duration")))
            copied = false
        }
        .onChange(of: copiedElsewhere) { copied = true }
    }

    /// The symbol's size when the look sets its own, for `glyphEdge`: `nil` (the theme's icon glyph there) when it takes
    /// the surrounding font, as the other glyph buttons do.
    private var glyph: CGFloat? {
        switch look {
        case .faint: faintSize
        case .control: nil
        }
    }

    private var faintSize: CGFloat { theme.length("font.label.size") }

    @ViewBuilder private var symbol: some View {
        let label = Label(copied ? "Copied" : label, systemImage: copied ? "checkmark" : "square.on.square")
        switch look {
        case .faint:
            // Its own color over the button's role: the symbol stays out of the way until it's needed.
            label
                .font(.system(size: faintSize))
                .foregroundStyle(copied ? theme.success.fg : theme.dim.opacity(0.55))
        case .control:
            label
        }
    }

    private var shown: Bool {
        switch reveal {
        case .always: return true
        case .onHover:
            #if os(macOS)
                return owner || hovered || copied
            #else
                return true
            #endif
        }
    }
}

extension EnvironmentValues {
    /// The pointer is over the view a hover-revealed copy button belongs to (a message, a turn's footer).
    @Entry var copyHover = false
}

extension View {
    /// Tracks the pointer over this view for the hover-revealed copy buttons inside it (`PitonCopyButton`'s `.onHover`).
    func copyHoverArea() -> some View {
        modifier(CopyHoverArea())
    }
}

private struct CopyHoverArea: ViewModifier {
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .environment(\.copyHover, hovered)
    }
}
