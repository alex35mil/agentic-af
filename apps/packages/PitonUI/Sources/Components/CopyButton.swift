import SwiftUI

/// A small, faint copy symbol (`square.on.square` at the label size, fainter than the dim color) that puts `text` on the
/// pasteboard, then shows a check for the toast's duration: a code block's, an agent message's. A `.glyph` button: its
/// hit room is an icon button's square around the symbol. `edges` are the sides where that room reaches past the
/// layout, so the symbol itself, not its room, lines up with the edge it sits at (`glyphEdge`, for this symbol's size).
struct PitonCopyButton: View {
    let label: String
    let edges: Edge.Set
    let text: () -> String
    @State private var copied = false
    @Environment(\.theme) private var theme

    init(_ label: String = "Copy", edges: Edge.Set = [], text: @escaping () -> String) {
        self.label = label
        self.edges = edges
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
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(theme.number("toast.duration")))
            copied = false
        }
    }
}
