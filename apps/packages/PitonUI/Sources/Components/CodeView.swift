import PitonKit
import SwiftUI

/// Code drawn as lines of runs in the code font, each run in its meaning's theme color: a highlighted block, a file, or
/// a diff. Optional line-number gutters (one number, or a diff's old and new), diff markers and backgrounds, and
/// sideways scrolling: lines never wrap. `.bounded` (a file, a diff) also scrolls down; the caller bounds the height.
/// `.whole` (a code block in a message) is as tall as its lines and scrolls only sideways.
///
/// The code is one native text view (`PitonTextView` over `CodeText`), so a selection spans every line; the gutters,
/// markers, and bands are drawn beside the text, outside the selection and a copy.
struct PitonCode: View {
    enum Height {
        case bounded, whole
    }

    /// The room around the code: `.tight` for a diff or a file, whose line bands run to the edges; `.roomy` for a
    /// message's code block, which reads as a block of its own.
    enum Inset {
        case tight, roomy
    }

    let rows: [CodeRow]
    var size: TextSize = .footnote
    var height: Height = .bounded
    var inset: Inset = .tight
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography
    /// The scroll view's width: the code is at least as wide, so a diff's bands reach its edge.
    @State private var visible: CGFloat = 0

    init(_ rows: [CodeRow], size: TextSize = .footnote, height: Height = .bounded, inset: Inset = .tight) {
        self.rows = rows
        self.size = size
        self.height = height
        self.inset = inset
    }

    static func horizontal(_ inset: Inset, theme: Theme) -> CGFloat {
        switch inset {
        case .tight: theme.space.s
        case .roomy: theme.space.m
        }
    }

    static func vertical(_ inset: Inset, theme: Theme) -> CGFloat {
        switch inset {
        case .tight: theme.space.xs
        case .roomy: theme.space.m
        }
    }

    var body: some View {
        let horizontal = Self.horizontal(inset, theme: theme)
        // Only a diff's bands need the code as wide as the view; plain code is as wide as its lines, so it's laid out
        // once, without waiting for the view's width.
        let banded = rows.contains { row in
            switch row {
            case .line(let line): line.change != .none
            case .gap: false
            }
        }
        let text = PitonTextView(
            source: CodeText(
                rows: rows, style: CodeStyle.cached(theme: theme, typography: typography, size: size),
                inset: horizontal, minWidth: banded ? max(visible, 0) : 0, trailing: horizontal)
        )
        .padding(.vertical, Self.vertical(inset, theme: theme))
        Group {
            switch height {
            case .bounded:
                ScrollView([.vertical, .horizontal]) { text }
            case .whole:
                ScrollView(.horizontal) { text }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
        }
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: {
            if banded { visible = $0 }
        }
    }
}
