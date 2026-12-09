import PitonKit
import SwiftUI

/// A message's Markdown (`MarkdownDocument`) as one native text view (`PitonTextView`), so a selection spans the whole
/// message: headings, paragraphs, lists and task lists, quotes, rules, and tables as its text (`MarkdownText`), and code
/// blocks embedded in it (`CodeBlockView`), highlighted by the core once they're closed. Fonts, colors, and spacing come
/// from the theme.
struct PitonMarkdown: View {
    let document: MarkdownDocument
    /// Highlights a code block: the core's reply, kept by content.
    let highlighter: CodeHighlighter
    /// The text's color: `.pending` for a queued message.
    var tone: MarkdownStyle.Tone = .primary
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        let style = MarkdownStyle.cached(theme: theme, typography: typography, tone: tone)
        PitonTextView(
            source: MarkdownText(
                document: document, style: style,
                codeBlocks: codeBlocks()),
            linkColor: theme.platformColor("color.accent.fg"))
    }

    /// A code block is drawn natively in the text: a view made once per block, given the block's new code as it
    /// streams.
    private func codeBlocks() -> MarkdownCodeBlocks {
        let look = CodeBlockLook.cached(theme: theme, typography: typography)
        return MarkdownCodeBlocks(id: "markdown") { [highlighter] code in
            let content = EmbeddedBlock.Content.native(
                make: { CodeBlockView(code: code, look: look, highlighter: highlighter) },
                update: { ($0 as? CodeBlockView)?.show(code) })
            return (content, look.height(code))
        }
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
