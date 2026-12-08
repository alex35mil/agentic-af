import SwiftUI

/// A small, faint copy symbol (`square.on.square` at the label size, fainter than the dim color) that puts `text` on the
/// pasteboard, then shows a check for the toast's duration: a code block's, an agent message's. A `.glyph` button, so
/// its hit room stays an icon button's square and it takes `glyphEdge()` at a row's or a card's edge.
struct PitonCopyButton: View {
    let label: String
    let text: () -> String
    @State private var copied = false
    @Environment(\.theme) private var theme

    init(_ label: String = "Copy", text: @escaping () -> String) {
        self.label = label
        self.text = text
    }

    var body: some View {
        Button {
            Pasteboard.copy(text())
            copied = true
        } label: {
            // Its own color over the button's role: the symbol stays out of the way until it's needed.
            Label(copied ? "Copied" : label, systemImage: copied ? "checkmark" : "square.on.square")
                .font(.system(size: theme.length("font.label.size")))
                .foregroundStyle(copied ? theme.success.fg : theme.dim.opacity(0.55))
        }
        .buttonStyle(PitonButton(.glyph, role: .quiet))
        .help(copied ? "Copied" : label)
        .fixedSize()
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(theme.number("toast.duration")))
            copied = false
        }
    }
}
