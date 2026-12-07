import PitonKit
import SwiftUI

/// Code drawn as lines of runs in the code font, each run in its meaning's theme color: a highlighted block, a file, or
/// a diff. Optional line-number gutters (one number, or a diff's old and new), diff markers and backgrounds, and
/// sideways scrolling: lines never wrap. `.bounded` (a file, a diff) also scrolls down, with lazy rows, so a long file
/// builds only what shows; the caller bounds the height. `.whole` (a code block in a message) is as tall as its lines
/// and scrolls only sideways.
struct PitonCode: View {
    enum Height {
        case bounded, whole
    }

    let rows: [CodeRow]
    var size: TextSize = .footnote
    var height: Height = .bounded
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    init(_ rows: [CodeRow], size: TextSize = .footnote, height: Height = .bounded) {
        self.rows = rows
        self.size = size
        self.height = height
    }

    var body: some View {
        switch height {
        case .bounded:
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) { lines }.modifier(style)
            }
        case .whole:
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) { lines }.modifier(style)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
    }

    private var lines: some View {
        let colors = SyntaxColors(theme)
        let gutters = Gutters(rows)
        return ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
            switch row {
            case .line(let line): lineView(line, colors: colors, gutters: gutters)
            case .gap(let lines): gap(lines)
            }
        }
    }

    private var style: CodeStyle { CodeStyle(font: typography.data(size), padding: theme.space.xs) }

    private func lineView(_ line: CodeLine, colors: SyntaxColors, gutters: Gutters) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.space.s) {
            if gutters.old > 0 { number(old(line.number), width: gutters.old) }
            if gutters.new > 0 { number(new(line.number), width: gutters.new) }
            if gutters.markers { Text(marker(line.change)).foregroundStyle(markerColor(line.change)) }
            Text(text(line.runs, colors: colors)).fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, theme.space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background(line.change))
    }

    private func gap(_ lines: Int) -> some View {
        Text(lines > 0 ? "⋯ \(lines) unchanged \(lines == 1 ? "line" : "lines")" : "⋯")
            .foregroundStyle(theme.dim)
            .padding(.horizontal, theme.space.s)
            .padding(.vertical, theme.space.xs / 2)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func number(_ value: Int?, width: Int) -> some View {
        Text(value.map(String.init) ?? "")
            .foregroundStyle(theme.dim)
            .frame(minWidth: CGFloat(width) * digitWidth, alignment: .trailing)
            .textSelection(.disabled)
    }

    /// About one digit of the code font: a gutter holds its widest number.
    private var digitWidth: CGFloat { theme.length(size.token) * 0.62 }

    private func text(_ runs: [CodeRun], colors: SyntaxColors) -> AttributedString {
        var text = AttributedString()
        for run in runs {
            var part = AttributedString(run.text)
            part.foregroundColor = run.meaning.map(colors.color) ?? theme.text
            text.append(part)
        }
        // An empty line keeps its height.
        if text.characters.isEmpty { text = AttributedString(" ") }
        return text
    }

    private func old(_ number: CodeLine.Number?) -> Int? {
        switch number {
        case .one(let value): value
        case .pair(let old, _): old
        case nil: nil
        }
    }

    private func new(_ number: CodeLine.Number?) -> Int? {
        switch number {
        case .one: nil
        case .pair(_, let new): new
        case nil: nil
        }
    }

    private func marker(_ change: CodeLine.Change) -> String {
        switch change {
        case .none: " "
        case .added: "+"
        case .removed: "-"
        }
    }

    private func markerColor(_ change: CodeLine.Change) -> Color {
        switch change {
        case .none: theme.dim
        case .added: theme.success.fg
        case .removed: theme.danger.fg
        }
    }

    private func background(_ change: CodeLine.Change) -> Color {
        switch change {
        case .none: .clear
        case .added: theme.success.fg.opacity(0.12)
        case .removed: theme.danger.fg.opacity(0.12)
        }
    }
}

/// The code font, selectable, with room above and below.
private struct CodeStyle: ViewModifier {
    let font: Font
    let padding: CGFloat

    func body(content: Content) -> some View {
        content.font(font).textSelection(.enabled).padding(.vertical, padding)
    }
}

/// The syntax colors, resolved once per draw instead of once per run.
private struct SyntaxColors {
    private let colors: [CodeMeaning: Color]

    init(_ theme: Theme) {
        colors = Dictionary(uniqueKeysWithValues: CodeMeaning.allCases.map { ($0, theme.syntax($0)) })
    }

    func color(_ meaning: CodeMeaning) -> Color { colors[meaning] ?? .primary }
}

/// Which gutters the rows need, and how many digits each holds.
private struct Gutters {
    var old = 0
    var new = 0
    var markers = false

    init(_ rows: [CodeRow]) {
        for case .line(let line) in rows {
            switch line.number {
            case .one(let value): old = max(old, String(value).count)
            case .pair(let o, let n):
                old = max(old, o.map { String($0).count } ?? 1)
                new = max(new, n.map { String($0).count } ?? 1)
            case nil: break
            }
            switch line.change {
            case .none: break
            case .added, .removed: markers = true
            }
        }
    }
}
