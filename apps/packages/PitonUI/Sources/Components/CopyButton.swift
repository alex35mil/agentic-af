import SwiftUI

/// A small copy symbol that puts `text` on the pasteboard, then shows a check for the toast's duration: a code block's,
/// an agent message's. A `.glyph` button, so it takes `glyphEdge()` at a row's or a card's edge.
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
        Button(copied ? "Copied" : label, systemImage: copied ? "checkmark" : "doc.on.doc") {
            Pasteboard.copy(text())
            copied = true
        }
        .buttonStyle(PitonButton(.glyph, role: copied ? .success : .quiet))
        .font(.system(size: theme.length("font.caption.size")))
        .help(copied ? "Copied" : label)
        .fixedSize()
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(theme.number("toast.duration")))
            copied = false
        }
    }
}
