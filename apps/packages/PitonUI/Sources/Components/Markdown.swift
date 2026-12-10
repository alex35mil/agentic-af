import PitonKit
import SwiftUI

/// A message's Markdown (`MarkdownDocument`) as one native text view (`PitonTextView`), so a selection spans the whole
/// message: headings, paragraphs, lists and task lists, quotes, rules, and tables as its text (`MarkdownText`), code
/// blocks embedded in it (`CodeBlockView`), highlighted by the core once they're closed, and Mermaid diagrams
/// (`DiagramBlockView`), laid out once and opened in the window's Inspector (`openInspector`); a diagram that can't be
/// drawn shows as code with a note. Fonts, colors, and spacing come from the theme.
struct PitonMarkdown: View {
    let document: MarkdownDocument
    /// Highlights a code block: the core's reply, kept by content.
    let highlighter: CodeHighlighter
    /// The text's color: `.pending` for a queued message.
    var tone: MarkdownStyle.Tone = .primary
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography
    @Environment(\.openInspector) private var openInspector
    /// The diagrams (by source) showing their source: kept while this view lives (scrolled far away and back, they
    /// show their drawing again).
    @State private var sources: Set<String> = []

    var body: some View {
        let style = MarkdownStyle.cached(theme: theme, typography: typography, tone: tone)
        PitonTextView(
            source: MarkdownText(
                document: document, style: style,
                embeds: embeds()),
            linkColor: theme.platformColor("color.accent.fg"))
    }

    /// Code blocks and diagrams are drawn natively in the text: a view made once per block, given the block's new code
    /// as it streams. A diagram is laid out when its block is built (its height is the layout's), once per source and
    /// look, and shows its drawing or, switched in its header, its source; one that can't be drawn is a code block
    /// with the reason after its language.
    private func embeds() -> MarkdownEmbeds {
        let look = CodeBlockLook.cached(theme: theme, typography: typography)
        let diagrams = DiagramLook.cached(theme: theme, typography: typography)
        let shown = $sources
        let showing = sources
        return MarkdownEmbeds(id: "markdown", sources: showing) { [highlighter, openInspector] embed in
            switch embed {
            case .code(let block):
                return Self.code(block, note: nil, look: look, highlighter: highlighter)
            case .diagram(let diagram):
                switch diagrams.diagram(diagram.source) {
                case .drawn(let drawn):
                    let page: MarkdownDiagram.Page = showing.contains(diagram.source) ? .source : .drawing
                    let actions = DiagramBlockView.Actions(
                        open: openInspector,
                        show: { page in
                            switch page {
                            case .drawing: shown.wrappedValue.remove(diagram.source)
                            case .source: shown.wrappedValue.insert(diagram.source)
                            }
                        })
                    let content = EmbeddedBlock.Content.native(
                        make: {
                            DiagramBlockView(
                                diagram: diagram, drawn: drawn, page: page, look: look, highlighter: highlighter,
                                actions: actions)
                        },
                        update: { view in
                            guard let view = view as? DiagramBlockView else { return false }
                            view.show(diagram, drawn: drawn, page: page, look: look)
                            return true
                        })
                    return (content, DiagramBlockView.height(diagram, drawn: drawn, page: page, look: look))
                case .failed(let failure):
                    return Self.code(
                        MarkdownCode(language: "mermaid", code: diagram.source, closed: true), note: failure.note,
                        look: look, highlighter: highlighter)
                }
            }
        }
    }

    /// A code block's view and height; `note` follows its language (why a diagram shows as code).
    @MainActor
    private static func code(
        _ code: MarkdownCode, note: String?, look: CodeBlockLook, highlighter: CodeHighlighter
    ) -> (content: EmbeddedBlock.Content, height: CGFloat) {
        let content = EmbeddedBlock.Content.native(
            make: { CodeBlockView(code: code, note: note, look: look, highlighter: highlighter) },
            update: { view in
                guard let view = view as? CodeBlockView else { return false }
                view.show(code, note: note, look: look)
                return true
            })
        return (content, look.height(code))
    }
}

extension MarkdownStyle {
    @MainActor private static var kept: [Tone: MarkdownStyle] = [:]

    /// The style for a theme and tone, built once while the theme stays: fonts and colors aren't built on every redraw.
    @MainActor
    static func cached(theme: Theme, typography: Typography, tone: Tone) -> MarkdownStyle {
        if let last = kept[tone], last.theme == theme, last.typography == typography { return last }
        let style = MarkdownStyle(theme: theme, typography: typography, tone: tone)
        kept[tone] = style
        return style
    }
}

extension CodeBlockLook {
    @MainActor private static var last: CodeBlockLook?

    /// The look for a theme, built once while the theme stays.
    @MainActor
    static func cached(theme: Theme, typography: Typography) -> CodeBlockLook {
        if let last, last.theme == theme, last.code.typography == typography { return last }
        let look = CodeBlockLook(theme: theme, typography: typography)
        last = look
        return look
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
