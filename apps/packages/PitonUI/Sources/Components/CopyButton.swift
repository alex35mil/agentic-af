import SwiftUI

/// A small, faint copy symbol (`square.on.square` at the label size, fainter than the dim color) that puts `text` on the
/// pasteboard, then shows a check for the toast's duration: a code block's, a message's. A `.glyph` button: its hit room
/// is an icon button's square around the symbol. `edges` are the sides where that room reaches past the layout, so the
/// symbol itself, not its room, lines up with the edge it sits at (`glyphEdge`, for this symbol's size).
///
/// `reveal` says when it shows: `.always`, or `.onHover`, hidden until the pointer is over what it belongs to (the
/// `copyHover` environment value that view sets) or over the button. Touch has no hover, so it always shows there.
struct PitonCopyButton: View {
    enum Reveal {
        case always, onHover
    }

    let label: String
    let edges: Edge.Set
    var reveal: Reveal
    /// Bumped when what it copies was copied another way (a key): it shows its check then too.
    var copiedElsewhere = 0
    let text: () -> String
    @State private var copied = false
    @State private var hovered = false
    @Environment(\.theme) private var theme
    @Environment(\.copyHover) private var owner

    init(
        _ label: String = "Copy", edges: Edge.Set = [], reveal: Reveal = .always, copiedElsewhere: Int = 0,
        text: @escaping () -> String
    ) {
        self.label = label
        self.edges = edges
        self.reveal = reveal
        self.copiedElsewhere = copiedElsewhere
        self.text = text
    }

    var body: some View {
        let glyph = theme.length("font.label.size")
        Button {
            Pasteboard.copy(text())
            copied = true
        } label: {
            // Its own color over the button's role: the symbol stays out of the way until it's needed.
            Label(copied ? "Copied" : label, systemImage: copied ? "checkmark" : "square.on.square")
                .font(.system(size: glyph))
                .foregroundStyle(copied ? theme.success.fg : theme.dim.opacity(0.55))
        }
        .buttonStyle(PitonButton(.glyph, role: .quiet))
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
