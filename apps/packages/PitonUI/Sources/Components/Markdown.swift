import PitonKit
import SwiftUI

/// A message's Markdown, block by block (`MarkdownDocument`): headings, paragraphs, lists and task lists, quotes, tables
/// that scroll sideways, rules, and code blocks drawn by `PitonCode`, highlighted by the core once they're closed. Fonts,
/// colors, and spacing come from the theme; each block's text is selectable.
struct PitonMarkdown: View {
    let document: MarkdownDocument
    /// Highlights a code block: the core's reply, kept by content.
    let highlighter: CodeHighlighter

    var body: some View {
        MarkdownBlocks(blocks: document.blocks, highlighter: highlighter)
    }
}

/// Asks the core to highlight code, and what it kept: `Store.highlight` and `Store.cachedHighlight`.
struct CodeHighlighter {
    let cached: @MainActor (_ language: String?, _ code: String) async -> HighlightedCode?
    let highlight: @MainActor (_ language: String?, _ code: String) async throws -> HighlightedCode

    @MainActor
    init(_ store: Store) {
        cached = { [weak store] language, code in await store?.cachedHighlight(language: language, code: code) }
        highlight = { [weak store] language, code in
            guard let store else { throw CancellationError() }
            return try await store.highlight(language: language, code: code)
        }
    }
}

private struct MarkdownBlocks: View {
    let blocks: [MarkdownBlock]
    let highlighter: CodeHighlighter
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                MarkdownBlockView(block: block, highlighter: highlighter)
                    .padding(.top, index == 0 ? 0 : gap(blocks[index - 1], block))
            }
        }
    }

    /// The room between two blocks: a paragraph's from the next paragraph, more around everything else (lists, quotes,
    /// tables, code, rules) and before a heading, so a message reads as separate blocks.
    private func gap(_ before: MarkdownBlock, _ after: MarkdownBlock) -> CGFloat {
        switch (before, after) {
        case (.paragraph, .paragraph), (.heading, .paragraph): theme.space.s
        case (_, .heading): theme.space.l
        case (.heading, _), (.paragraph, _), (.list, _), (.quote, _), (.table, _), (.rule, _), (.code, _):
            theme.space.m
        }
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let highlighter: CodeHighlighter
    @Environment(\.theme) private var theme

    var body: some View {
        switch block {
        case .heading(let level, let text):
            InlineText(text: text, size: Self.size(level))
                .fontWeight(level <= 2 ? .bold : .semibold)
        case .paragraph(let text):
            InlineText(text: text)
        case .list(let list):
            MarkdownListView(list: list, highlighter: highlighter)
        case .quote(let blocks):
            HStack(alignment: .top, spacing: theme.space.s) {
                Rectangle().fill(theme.hairline).frame(width: theme.markerWidth)
                MarkdownBlocks(blocks: blocks, highlighter: highlighter)
                    .foregroundStyle(theme.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .table(let table):
            MarkdownTableView(table: table)
        case .rule:
            PitonDivider()
        case .code(let code):
            MarkdownCodeView(code: code, highlighter: highlighter)
        }
    }

    private static func size(_ level: Int) -> TextSize {
        switch level {
        case 1: .headline
        case 2: .body
        default: .callout
        }
    }
}

/// Inline text in the content font: inline code in the code font on its fill (`markdown.code.background`, translucent so
/// a selection shows through it, in the theme's small corners, with room on its sides), links in the accent color.
/// Emphasis, strong, and strikethrough come from the text's own inline intents.
///
/// The room around inline code is kerning on the characters on either side of it, not added characters, so a copy has
/// the text as written. Its fill is drawn by `InlineCodeFills` behind the runs marked `InlineCode`.
private struct InlineText: View {
    let text: AttributedString
    var size: TextSize = .body
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        // Only text with inline code takes the renderer: a custom renderer draws its text itself, which plain text
        // doesn't need.
        if hasCode {
            plain(styled)
                .textRenderer(
                    InlineCodeFills(
                        fill: theme.color("markdown.code.background"), room: room,
                        shape: PitonShape(radius: theme.corner(.s) * 0.75, in: theme))
                )
        } else {
            plain(Text(text))
        }
    }

    private func plain(_ text: Text) -> some View {
        text
            .font(typography.content(size))
            .foregroundStyle(theme.text)
            .tint(theme.accent.fg)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var hasCode: Bool {
        text.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true }
    }

    /// The room on each side of inline code.
    private var room: CGFloat { theme.space.xs }

    /// The text as one `Text`, its code runs in the code font, marked, and roomed.
    private var styled: Text {
        var text = text
        let code = typography.data(size)
        let ranges = text.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }.map(\.range)
        for range in ranges {
            text[range].font = code
            // Room after it: its last character's kern. Room before it: the character before's.
            let last = text.index(beforeCharacter: range.upperBound)
            text[last..<range.upperBound].kern = room * 2
            if range.lowerBound > text.startIndex {
                let before = text.index(beforeCharacter: range.lowerBound)
                text[before..<range.lowerBound].kern = room * 2
            }
        }
        guard !ranges.isEmpty else { return Text(text) }
        var result = Text("")
        for run in text.runs {
            let part = Text(AttributedString(text[run.range]))
            let marked =
                run.inlinePresentationIntent?.contains(.code) == true ? part.customAttribute(InlineCode()) : part
            result = Text("\(result)\(marked)")
        }
        return result
    }
}

/// Marks inline code's runs for `InlineCodeFills`.
private struct InlineCode: TextAttribute {}

/// Draws inline code's fill behind its runs: one shape per stretch of code on a line (a run splits where its kerning
/// changes), from half the room before it to half the room after it, then the text over it.
private struct InlineCodeFills: TextRenderer {
    let fill: Color
    let room: CGFloat
    let shape: PitonShape

    var displayPadding: EdgeInsets { EdgeInsets(top: 0, leading: room, bottom: 0, trailing: room) }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            var stretch: CGRect?
            for run in line {
                if run[InlineCode.self] != nil {
                    stretch = stretch.map { $0.union(run.typographicBounds.rect) } ?? run.typographicBounds.rect
                } else if let code = stretch {
                    fill(code, in: &context)
                    stretch = nil
                }
            }
            if let code = stretch { fill(code, in: &context) }
        }
        for line in layout { context.draw(line) }
    }

    /// The stretch's bounds take its last character's kern (the room after it, `2 room`); the room before it is the
    /// character before's. The fill reaches half of each.
    private func fill(_ code: CGRect, in context: inout GraphicsContext) {
        let rect = CGRect(x: code.minX - room, y: code.minY, width: code.width, height: code.height)
        context.fill(shape.path(in: rect), with: .color(fill))
    }
}

private struct MarkdownListView: View {
    let list: MarkdownList
    let highlighter: CodeHighlighter
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.xs) {
            ForEach(Array(list.items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: theme.space.s) {
                    marker(index, item.task)
                        .frame(minWidth: theme.space.l, alignment: .trailing)
                    MarkdownBlocks(blocks: item.blocks, highlighter: highlighter)
                }
            }
        }
    }

    @ViewBuilder
    private func marker(_ index: Int, _ task: MarkdownList.Task) -> some View {
        switch task {
        case .open:
            Image(systemName: "square").foregroundStyle(theme.dim).accessibilityLabel("To do")
        case .done:
            Image(systemName: "checkmark.square.fill").foregroundStyle(theme.accent.fg).accessibilityLabel("Done")
        case .none:
            switch list.kind {
            case .ordered(let start):
                Text("\(start + index).").font(typography.content()).foregroundStyle(theme.secondary).monospacedDigit()
            case .unordered:
                Text("•").font(typography.content()).foregroundStyle(theme.secondary)
            }
        }
    }
}

private struct MarkdownTableView: View {
    let table: MarkdownTable
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow { cells(table.header).fontWeight(.semibold) }
                ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                    PitonDivider().gridCellUnsizedAxes(.horizontal)
                    GridRow { cells(row) }
                }
            }
            // The theme's panel corners, as the code blocks': an outline, not a clip (nothing inside has a fill to cut, and
            // a clip masks the block on every redraw).
            .overlay(
                PitonShape(.m, in: theme).inset(by: theme.borderWidth / 2).stroke(
                    theme.hairline, lineWidth: theme.borderWidth))
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }

    private func cells(_ row: [AttributedString]) -> some View {
        ForEach(Array(row.enumerated()), id: \.offset) { column, cell in
            InlineText(text: cell, size: .callout)
                .padding(.horizontal, theme.space.s)
                .padding(.vertical, theme.space.xs)
                .gridColumnAlignment(alignment(column))
        }
    }

    private func alignment(_ column: Int) -> HorizontalAlignment {
        switch table.columns[column] {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}

/// A code block: a header with its language and a copy button, then its code, plain at once, highlighted when the core
/// answers. Code still streaming stays plain.
private struct MarkdownCodeView: View {
    let code: MarkdownCode
    let highlighter: CodeHighlighter
    @Environment(\.theme) private var theme
    @State private var highlighted: HighlightedCode?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: theme.space.s) {
                if let language = code.language {
                    SectionLabel(language)
                }
                Spacer(minLength: 0)
                PitonCopyButton("Copy code", edges: [.trailing, .vertical]) { code.code }
            }
            .padding(.horizontal, theme.space.m)
            .padding(.vertical, theme.space.xs)
            PitonDivider()
            PitonCode(rows, size: .footnote, height: .whole, inset: .roomy)
        }
        // The theme's panel corners (rounded or chamfered), as cards have. No clip: nothing inside has a fill to cut, and a
        // clip masks the block on every redraw.
        .pitonShape(.m, fill: theme.base, border: theme.hairline)
        .task(id: code) {
            highlighted = nil
            guard code.closed else { return }
            if let kept = await highlighter.cached(code.language, code.code) {
                highlighted = kept
                return
            }
            highlighted = try? await highlighter.highlight(code.language, code.code)
        }
    }

    private var rows: [CodeRow] {
        if let highlighted { return CodeRow.lines(highlighted) }
        return code.code.split(separator: "\n", omittingEmptySubsequences: false).map {
            .line(CodeLine(runs: [CodeRun(text: String($0))], number: nil, change: .none))
        }
    }
}
