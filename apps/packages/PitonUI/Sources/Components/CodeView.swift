import PitonKit
import SwiftUI

/// Code drawn as lines of runs in the code font, each run in its meaning's theme color: a highlighted block, a file, or
/// a diff. Optional line-number gutters (one number, or a diff's old and new), diff markers and backgrounds, and
/// sideways scrolling: lines never wrap. `.bounded` (a file, a diff) also scrolls down, with lazy rows, so a long file
/// builds only what shows; the caller bounds the height. `.whole` (a code block in a message) is as tall as its lines
/// and scrolls only sideways.
///
/// The code between two gaps is one `Text` (`Stretch`), so a selection spans its lines; the gutters and markers are
/// columns beside it, outside the selection. `.bounded` cuts a stretch every `Self.stretch` lines, so its lazy stack
/// still builds only what shows: a selection there spans at most that many lines.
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

    init(_ rows: [CodeRow], size: TextSize = .footnote, height: Height = .bounded, inset: Inset = .tight) {
        self.rows = rows
        self.size = size
        self.height = height
        self.inset = inset
    }

    private var horizontal: CGFloat {
        switch inset {
        case .tight: theme.space.s
        case .roomy: theme.space.m
        }
    }

    private var vertical: CGFloat {
        switch inset {
        case .tight: theme.space.xs
        case .roomy: theme.space.m
        }
    }

    /// The most lines a `.bounded` stretch holds.
    static let stretch = 200

    var body: some View {
        switch height {
        case .bounded:
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) { segments(Segment.split(rows, every: Self.stretch)) }
                    .modifier(style)
            }
        case .whole:
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) { segments(Segment.split(rows, every: nil)) }.modifier(style)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
    }

    private func segments(_ segments: [Segment]) -> some View {
        let colors = SyntaxColors(theme)
        let gutters = Gutters(rows)
        return ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
            switch segment {
            case .lines(let lines): stretch(lines, colors: colors, gutters: gutters)
            case .gap(let lines): gap(lines)
            }
        }
    }

    private var style: CodeStyle { CodeStyle(font: typography.data(size), padding: vertical) }

    /// Lines as columns of one text each: the gutters' numbers, the diff markers, and the code. Every line is one line
    /// of each (nothing wraps), so they line up; a diff line's background is a band of that line's height.
    private func stretch(_ lines: [CodeLine], colors: SyntaxColors, gutters: Gutters) -> some View {
        HStack(alignment: .top, spacing: theme.space.s) {
            if gutters.old > 0 { numbers(lines.map { old($0.number) }, width: gutters.old) }
            if gutters.new > 0 { numbers(lines.map { new($0.number) }, width: gutters.new) }
            if gutters.markers { Text(markers(lines)).textSelection(.disabled) }
            Text(text(lines, colors: colors)).fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, horizontal)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if lines.contains(where: { $0.change != .none }) {
                VStack(spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        background(line.change).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
    }

    private func gap(_ lines: Int) -> some View {
        Text(lines > 0 ? "⋯ \(lines) unchanged \(lines == 1 ? "line" : "lines")" : "⋯")
            .foregroundStyle(theme.dim)
            .padding(.horizontal, horizontal)
            .padding(.vertical, theme.space.xs / 2)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func numbers(_ values: [Int?], width: Int) -> some View {
        Text(values.map { $0.map(String.init) ?? " " }.joined(separator: "\n"))
            .foregroundStyle(theme.dim)
            .multilineTextAlignment(.trailing)
            .frame(minWidth: CGFloat(width) * digitWidth, alignment: .trailing)
            .fixedSize()
            .textSelection(.disabled)
    }

    private func markers(_ lines: [CodeLine]) -> AttributedString {
        var text = AttributedString()
        for (index, line) in lines.enumerated() {
            var mark = AttributedString(marker(line.change) + (index < lines.count - 1 ? "\n" : ""))
            mark.foregroundColor = markerColor(line.change)
            text.append(mark)
        }
        return text
    }

    /// About one digit of the code font: a gutter holds its widest number.
    private var digitWidth: CGFloat { theme.length(size.token) * 0.62 }

    /// The lines as one text, joined by newlines; each run in its meaning's color.
    private func text(_ lines: [CodeLine], colors: SyntaxColors) -> AttributedString {
        var text = AttributedString()
        for (index, line) in lines.enumerated() {
            for run in line.runs {
                var part = AttributedString(run.text)
                part.foregroundColor = run.meaning.map(colors.color) ?? theme.text
                text.append(part)
            }
            // An empty last line keeps its height: a text drops a trailing newline's.
            if index == lines.count - 1, line.runs.allSatisfy(\.text.isEmpty) { text.append(AttributedString(" ")) }
            if index < lines.count - 1 { text.append(AttributedString("\n")) }
        }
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

/// The rows as stretches of lines, split at gaps and, when `every` says, every that many lines.
private enum Segment {
    case lines([CodeLine])
    case gap(Int)

    static func split(_ rows: [CodeRow], every limit: Int?) -> [Segment] {
        var segments: [Segment] = []
        var lines: [CodeLine] = []
        func close() {
            if !lines.isEmpty { segments.append(.lines(lines)) }
            lines = []
        }
        for row in rows {
            switch row {
            case .line(let line):
                lines.append(line)
                if let limit, lines.count == limit { close() }
            case .gap(let count):
                close()
                segments.append(.gap(count))
            }
        }
        close()
        return segments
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
