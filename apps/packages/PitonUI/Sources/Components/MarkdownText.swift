import PitonKit
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// The theme's look for a message's text in a native text view, built once per theme: fonts, colors, spacing, and the
/// marks `DecoratedFragment` draws.
struct MarkdownStyle: Equatable {
    /// The text's color: a sent message's, or a queued one's, dimmed as it waits.
    enum Tone: Hashable {
        case primary, pending
    }

    let theme: Theme
    let typography: Typography
    let tone: Tone

    @MainActor
    init(theme: Theme, typography: Typography, tone: Tone) {
        self.theme = theme
        self.typography = typography
        self.tone = tone
        body = typography.platformContent(.message(.text))
        callout = typography.platformContent(.message(.subheading))
        headline = typography.platformContent(.message(.heading))
        code = typography.platformData(.message(.text))
        calloutCode = typography.platformData(.message(.subheading))
        text =
            switch tone {
            case .primary: theme.platformColor("color.text.primary")
            case .pending: theme.platformColor("queued.text.color")
            }
        secondary = theme.platformColor("color.text.secondary")
        accent = theme.platformColor("color.accent.fg")
        lineSpacing = theme.lineSpacing
        space = theme.space
        codeFill = theme.resolvedColor("markdown.code.background")
        codeRadius = theme.corner(.s) * 0.75
        line = theme.resolvedColor("color.border")
        lineWidth = theme.borderWidth
        barWidth = theme.markerWidth
        dim = theme.resolvedColor("color.text.tertiary")
        accentFill = theme.resolvedColor("color.accent.fg")
        onAccent = theme.resolvedColor("color.accent.on-fill")
    }

    static func == (a: MarkdownStyle, b: MarkdownStyle) -> Bool {
        a.theme == b.theme && a.typography == b.typography && a.tone == b.tone
    }

    let body, callout, headline, code, calloutCode: PlatformFont
    let text, secondary, accent: PlatformColor
    let lineSpacing: CGFloat
    let space: Spacing
    let codeFill: CGColor
    let codeRadius: CGFloat
    let line: CGColor
    let lineWidth: CGFloat
    let barWidth: CGFloat
    let dim, accentFill, onAccent: CGColor

    /// The room on each side of inline code.
    var codeRoom: CGFloat { space.xs }
}

/// A block a message draws as an embedded view in its text (`EmbeddedBlock`).
enum MarkdownEmbed {
    case code(MarkdownCode)
    case diagram(MarkdownDiagram)

    /// What a copy of it gives: the code, or the diagram's source.
    var copy: String {
        switch self {
        case .code(let code): code.code
        case .diagram(let diagram): diagram.source
        }
    }
}

/// How a message draws its embedded blocks (code, diagrams): made by the view that shows the message, which knows how to
/// highlight code and lay out diagrams. Compared by `id` (a closure has no equality) and the diagrams showing their
/// source, so a text with the same embeds compares equal and a diagram switched to its source rebuilds its block.
struct MarkdownEmbeds: Equatable {
    let id: AnyHashable
    /// The diagrams (by source) showing their source instead of the drawing: their block is that tall.
    let sources: Set<String>
    /// What draws an embedded block, and its height.
    let make: @MainActor (MarkdownEmbed) -> (content: EmbeddedBlock.Content, height: CGFloat)

    static func == (a: MarkdownEmbeds, b: MarkdownEmbeds) -> Bool { a.id == b.id && a.sources == b.sources }

    /// The sources among `block`'s diagrams (its own, or nested) that show their source: what its piece is built from.
    func sources(in block: MarkdownBlock) -> Set<String> {
        guard !sources.isEmpty else { return [] }
        switch block {
        case .diagram(let diagram): return sources.contains(diagram.source) ? [diagram.source] : []
        case .heading, .paragraph, .rule, .table, .code: return []
        case .quote(let blocks): return blocks.reduce(into: []) { $0.formUnion(sources(in: $1)) }
        case .list(let list):
            return list.items.reduce(into: []) { all, item in
                for block in item.blocks { all.formUnion(sources(in: block)) }
            }
        }
    }
}

/// A table too wide for its message: its rows in a text view that doesn't wrap, scrolling sideways.
private struct WideTable: View {
    let text: NSAttributedString
    let style: MarkdownStyle

    var body: some View {
        ScrollView(.horizontal) {
            PitonTextView(source: TableText(text: text, style: style))
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }
}

/// A wide table's rows, as `PitonTextView` text that doesn't wrap.
struct TableText: TextSource {
    let text: NSAttributedString
    let style: MarkdownStyle

    var wraps: Bool { false }
    /// The outline's room above the first row (its pad, which TextKit drops on a text's first paragraph) and below the
    /// last.
    var vertical: CGFloat { style.space.xs }

    static func == (a: TableText, b: TableText) -> Bool { a.text.isEqual(b.text) && a.style == b.style }

    func pieces(width: CGFloat) -> [TextPiece] {
        [TextPiece(key: ObjectIdentifier(text)) { [text] in text }]
    }

    /// The rows' height laid out unbounded, with the outline's room above and below.
    @MainActor
    static func height(_ text: NSAttributedString, style: MarkdownStyle) -> CGFloat {
        let storage = NSTextContentStorage()
        let manager = NSTextLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 1_000_000, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.textContainer = container
        storage.addTextLayoutManager(manager)
        storage.attributedString = text
        manager.ensureLayout(for: manager.documentRange)
        return ceil(manager.usageBoundsForTextContainer.height) + style.space.xs * 2
    }
}

/// A message's Markdown as text for one native text view: each top-level block a piece (`TextPiece`), so a streaming
/// message rebuilds only its changed blocks.
struct MarkdownText: TextSource {
    let document: MarkdownDocument
    let style: MarkdownStyle
    let embeds: MarkdownEmbeds

    var wraps: Bool { true }
    /// Inline code's room before a line's first character and after its last.
    var bleed: CGFloat { style.codeRoom }

    static func == (a: MarkdownText, b: MarkdownText) -> Bool {
        a.document == b.document && a.style == b.style && a.embeds == b.embeds
    }

    func pieces(width: CGFloat) -> [TextPiece] {
        let blocks = document.blocks
        return blocks.enumerated().map { index, block in
            let previous = index == 0 ? nil : blocks[index - 1]
            let last = index == blocks.count - 1
            // A block holding a table (its fit), code, or a diagram (its block's width) is built for the width; text
            // wraps by itself.
            let key = PieceKey(
                index: index, block: block, previous: previous, last: last,
                width: Self.sized(block) ? width : nil, sources: embeds.sources(in: block))
            return TextPiece(key: key) { [style, embeds] in
                var builder = MarkdownBuilder(style: style, width: width, embeds: embeds, top: index)
                builder.top(block, after: previous, last: last)
                return builder.output
            }
        }
    }

    /// Whether `block` is built for a width: a table, code, a diagram, or a list or quote holding one.
    private static func sized(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .table, .code, .diagram: true
        case .heading, .paragraph, .rule: false
        case .quote(let blocks): blocks.contains(where: sized)
        case .list(let list): list.items.contains { $0.blocks.contains(where: sized) }
        }
    }

    private struct PieceKey: Hashable {
        let index: Int
        let block: MarkdownBlock
        let previous: MarkdownBlock?
        let last: Bool
        let width: CGFloat?
        /// Its diagrams showing their source.
        let sources: Set<String>
    }
}

/// Where a paragraph sits: its indent and the quote bars and list markers around it.
private struct Context {
    var indent: CGFloat = 0
    var bars: [CGFloat] = []
}

/// Builds blocks into one attributed string. Each paragraph ends with a newline, except the message's last.
@MainActor
private struct MarkdownBuilder {
    let style: MarkdownStyle
    let width: CGFloat
    let embeds: MarkdownEmbeds
    /// The top-level block being built: with `embeddedCount`, the slot of each embedded block in it.
    let top: Int
    var embeddedCount = 0
    var output = NSMutableAttributedString()

    init(style: MarkdownStyle, width: CGFloat, embeds: MarkdownEmbeds, top: Int) {
        self.style = style
        self.width = width
        self.embeds = embeds
        self.top = top
    }

    /// The next embedded block's slot: where it is in the message, so its view stays as the block grows.
    private mutating func slot() -> AnyHashable {
        embeddedCount += 1
        return [top, embeddedCount]
    }

    /// A top-level block: the room before it from the block before (as `PitonMarkdown` spaced them), and its newline
    /// unless it's the last.
    mutating func top(_ block: MarkdownBlock, after previous: MarkdownBlock?, last: Bool) {
        let before = previous.map { gap($0, block) } ?? 0
        self.block(block, context: Context(), before: before)
        if last, output.length > 0, output.string.hasSuffix("\n") {
            output.deleteCharacters(in: NSRange(location: output.length - 1, length: 1))
        }
        joinBars()
    }

    /// Marks the quote bars each paragraph shares with the one before (`ParagraphDecoration.joined`), so a quote's bar
    /// runs on through the room between its paragraphs. A quote is one top-level block, so its paragraphs are all in
    /// this output.
    private func joinBars() {
        var previous: [CGFloat] = []
        let string = output.string as NSString
        var location = 0
        while location < output.length {
            let range = string.paragraphRange(for: NSRange(location: location, length: 0))
            let decoration =
                output.attribute(.pitonParagraph, at: range.location, effectiveRange: nil)
                as? ParagraphDecoration
            let bars = decoration?.bars ?? []
            if let decoration {
                decoration.joined = zip(bars, previous).prefix { $0 == $1 }.count
            }
            previous = bars
            location = NSMaxRange(range)
        }
    }

    /// The room between two blocks: a paragraph's from the next paragraph, more around everything else (lists, quotes,
    /// tables, code, rules) and before a heading.
    private func gap(_ before: MarkdownBlock, _ after: MarkdownBlock) -> CGFloat {
        switch (before, after) {
        case (.paragraph, .paragraph), (.heading, .paragraph): style.space.s
        case (_, .heading): style.space.l
        case (.heading, _), (.paragraph, _), (.list, _), (.quote, _), (.table, _), (.rule, _), (.code, _),
            (.diagram, _):
            style.space.m
        }
    }

    private mutating func block(_ block: MarkdownBlock, context: Context, before: CGFloat) {
        switch block {
        case .heading(let level, let text):
            let font = Self.bold(level <= 2 ? style.headline : style.callout, heavy: level <= 2)
            paragraph(text, font: font, code: style.code, context: context, before: before)
        case .paragraph(let text):
            paragraph(text, font: style.body, code: style.code, context: context, before: before)
        case .list(let list):
            self.list(list, context: context, before: before)
        case .quote(let blocks):
            var inner = context
            inner.bars.append(context.indent)
            inner.indent += style.barWidth + style.space.s
            // Full-strength text, as the quote's SwiftUI text drew it (its own foreground style won over the quote's).
            for (index, child) in blocks.enumerated() {
                self.block(child, context: inner, before: index == 0 ? before : gap(blocks[index - 1], child))
            }
        case .rule:
            let decoration = ParagraphDecoration(
                bars: context.bars, rule: context.indent, line: style.line, lineWidth: style.lineWidth,
                barWidth: style.barWidth)
            var attributes = paragraphAttributes(font: style.body, context: context, before: before)
            attributes[.pitonParagraph] = decoration
            attributes[.pitonCopy] = ""
            output.append(NSAttributedString(string: "\u{200B}\n", attributes: attributes))
        case .table(let table):
            self.table(table, context: context, before: before)
        case .code(let code):
            embed(.code(code), context: context, before: before)
        case .diagram(let diagram):
            embed(.diagram(diagram), context: context, before: before)
        }
    }

    private mutating func list(_ list: MarkdownList, context: Context, before: CGFloat) {
        let gutter = style.space.l
        for (index, item) in list.items.enumerated() {
            var inner = context
            inner.indent += gutter + style.space.s
            let marker: ParagraphDecoration.Marker
            switch item.task {
            case .open, .done:
                let size = style.body.pointSize * 0.85
                marker = .box(
                    done: item.task == .done, x: context.indent + gutter - size, size: size, stroke: style.dim,
                    fill: style.accentFill, check: style.onAccent)
            case .none:
                let label =
                    switch list.kind {
                    case .ordered(let start): "\(start + index)."
                    case .unordered: "•"
                    }
                marker = .text(
                    NSAttributedString(
                        string: label,
                        attributes: [
                            .font: Self.monospacedDigits(style.body),
                            .foregroundColor: style.theme.resolvedColor("color.text.secondary"),
                        ]),
                    trailing: context.indent + gutter)
            }
            for (child, block) in item.blocks.enumerated() {
                let room =
                    child == 0
                    ? (index == 0 ? before : style.space.xs)
                    : gap(item.blocks[child - 1], block)
                let start = output.length
                self.block(block, context: inner, before: room)
                if child == 0, output.length > start {
                    // The marker goes on the item's first paragraph.
                    let existing =
                        output.attribute(.pitonParagraph, at: start, effectiveRange: nil) as? ParagraphDecoration
                    output.addAttribute(
                        .pitonParagraph,
                        value: ParagraphDecoration(
                            marker: marker, bars: existing?.bars ?? inner.bars, rule: existing?.rule,
                            table: existing?.table, line: style.line, lineWidth: style.lineWidth,
                            barWidth: style.barWidth),
                        range: NSRange(location: start, length: 1))
                }
            }
        }
    }

    /// A table that fits: tab-aligned rows in the message's text, one paragraph each, with its lines drawn around them.
    /// One that doesn't: the same rows in their own text view that scrolls sideways, embedded (`EmbeddedBlock`), so a
    /// selection that crosses it takes it whole and a copy gives its rows as tab-separated cells.
    private mutating func table(_ table: MarkdownTable, context: Context, before: CGFloat) {
        let rows = tableRows(table, at: context.indent, bars: context.bars, before: before)
        let available = max(width - context.indent, 1)
        guard rows.width > available else {
            output.append(rows.text)
            return
        }
        // Its own rows from the leading edge, with no room before (the attachment's paragraph has it) and no newline
        // after the last.
        let alone = NSMutableAttributedString(attributedString: tableRows(table, at: 0, bars: [], before: 0).text)
        if alone.string.hasSuffix("\n") { alone.deleteCharacters(in: NSRange(location: alone.length - 1, length: 1)) }
        embed(
            .swiftUI(AnyView(WideTable(text: alone, style: style))),
            size: CGSize(width: available, height: TableText.height(alone, style: style)),
            copy: CopiedText.plain(alone, in: NSRange(location: 0, length: alone.length)), context: context,
            before: before)
    }

    /// A block drawn by its own view, as a paragraph of its own: its character takes the view's room, and a copy gives
    /// `copy` and a newline for it.
    private mutating func embed(
        _ content: EmbeddedBlock.Content, size: CGSize, copy: String, context: Context, before: CGFloat
    ) {
        var attributes = paragraphAttributes(font: style.body, context: context, before: before)
        attributes[.pitonCopy] = copy + "\n"
        attributes[.pitonParagraph] = ParagraphDecoration(
            bars: context.bars, line: style.line, lineWidth: style.lineWidth, barWidth: style.barWidth)
        output.append(EmbeddedBlock(slot: slot(), content: content, size: size).character(attributes))
        var newline = paragraphAttributes(font: style.body, context: context, before: before)
        newline[.pitonCopy] = ""
        output.append(NSAttributedString(string: "\n", attributes: newline))
    }

    /// A table's rows as tab-aligned paragraphs from `x`, and how wide they are with their outline.
    private func tableRows(_ table: MarkdownTable, at x: CGFloat, bars: [CGFloat], before: CGFloat) -> (
        text: NSAttributedString, width: CGFloat
    ) {
        let output = NSMutableAttributedString()
        // Room between columns (`pad` on each side) and above and below a row's text (`vpad`), as the table's cells had.
        let pad = style.space.s
        let vpad = style.space.xs
        let font = style.callout
        let header = [table.header] + table.rows
        func cell(_ text: AttributedString, bold: Bool) -> NSAttributedString {
            inline(text, font: bold ? Self.bold(font, heavy: false) : font, code: style.calloutCode, color: nil)
        }
        let rows = header.enumerated().map { row, cells in cells.map { cell($0, bold: row == 0) } }
        let widths = table.columns.indices.map { column in
            rows.map { ceil($0[column].size().width) }.max() ?? 0
        }
        var stops: [NSTextTab] = []
        // The lines between columns, from the table's leading edge: in the middle of the room between two cells.
        var lines: [CGFloat] = []
        var at = x + pad
        for (column, width) in widths.enumerated() {
            let alignment: NSTextAlignment =
                switch table.columns[column] {
                case .leading: .left
                case .center: .center
                case .trailing: .right
                }
            let location: CGFloat =
                switch table.columns[column] {
                case .leading: at
                case .center: at + width / 2
                case .trailing: at + width
                }
            if column > 0 || alignment != .left {
                stops.append(NSTextTab(textAlignment: alignment, location: location))
            }
            if column < widths.count - 1 { lines.append(at + width + pad - x - style.lineWidth / 2) }
            at += width + pad * 2
        }
        let total = at - pad - x
        for (index, cells) in rows.enumerated() {
            let paragraph = NSMutableParagraphStyle()
            paragraph.tabStops = stops
            paragraph.defaultTabInterval = 0
            paragraph.firstLineHeadIndent = x + pad
            paragraph.headIndent = x + pad
            // A row is one line: no line spacing.
            paragraph.paragraphSpacingBefore = (index == 0 ? before : 0) + vpad
            paragraph.paragraphSpacing = vpad
            paragraph.lineBreakMode = .byClipping
            let line = NSMutableAttributedString()
            for (column, text) in cells.enumerated() {
                if column > 0 || table.columns[column] != .leading {
                    line.append(NSAttributedString(string: "\t", attributes: [.font: font]))
                }
                line.append(text)
            }
            line.append(NSAttributedString(string: "\n", attributes: [.font: font]))
            let range = NSRange(location: 0, length: line.length)
            line.addAttribute(.paragraphStyle, value: paragraph, range: range)
            line.addAttribute(
                .pitonParagraph,
                value: ParagraphDecoration(
                    bars: bars,
                    table: .init(
                        x: x, width: total, columns: lines, first: index == 0, last: index == rows.count - 1, pad: vpad,
                        lineSpacing: 0, shape: PitonShape(.m, in: style.theme)),
                    line: style.line,
                    lineWidth: style.lineWidth, barWidth: style.barWidth),
                range: NSRange(location: 0, length: 1))
            output.append(line)
        }
        // The last row's newline ends the table's paragraph in a text of its own.
        return (output, total)
    }

    /// Code or a diagram, drawn by its own view as wide as the message's room.
    private mutating func embed(_ item: MarkdownEmbed, context: Context, before: CGFloat) {
        let available = max(width - context.indent, 1)
        let block = embeds.make(item)
        embed(
            block.content, size: CGSize(width: available, height: block.height), copy: item.copy, context: context,
            before: before)
    }

    private mutating func paragraph(
        _ text: AttributedString, font: PlatformFont, code: PlatformFont, context: Context, before: CGFloat
    ) {
        let start = output.length
        output.append(inline(text, font: font, code: code, color: nil))
        output.append(NSAttributedString(string: "\n", attributes: [.font: font]))
        // Only the paragraph's style over its range: its runs keep their own fonts (strong, emphasis, inline code).
        let range = NSRange(location: start, length: output.length - start)
        if let paragraph = paragraphAttributes(font: font, context: context, before: before)[.paragraphStyle] {
            output.addAttribute(.paragraphStyle, value: paragraph, range: range)
        }
        if !context.bars.isEmpty {
            output.addAttribute(
                .pitonParagraph,
                value: ParagraphDecoration(
                    bars: context.bars, line: style.line, lineWidth: style.lineWidth, barWidth: style.barWidth),
                range: NSRange(location: start, length: 1))
        }
    }

    private func paragraphAttributes(font: PlatformFont, context: Context, before: CGFloat) -> [NSAttributedString
        .Key: Any]
    {
        let paragraph = NSMutableParagraphStyle()
        paragraph.firstLineHeadIndent = context.indent
        paragraph.headIndent = context.indent
        paragraph.lineSpacing = style.lineSpacing
        paragraph.paragraphSpacingBefore = before
        return [.paragraphStyle: paragraph, .font: font]
    }

    /// Inline text: emphasis, strong, strikethrough, links, and inline code on its fill with room on its sides (kerning
    /// on the characters around it, so a copy has the text as written). Soft breaks are spaces, hard breaks line
    /// separators (a copy turns them into newlines).
    private func inline(_ text: AttributedString, font: PlatformFont, code: PlatformFont, color: PlatformColor?)
        -> NSAttributedString
    {
        let result = NSMutableAttributedString()
        let room = style.codeRoom
        let mark = InlineCodeMark(fill: style.codeFill, radius: style.codeRadius, room: room, font: code)
        for run in text.runs {
            var string = String(text[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.lineBreak) { string = "\u{2028}" }
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color ?? style.text]
            var runFont = font
            if intent.contains(.code) {
                runFont = code
                attributes[.pitonInlineCode] = mark
            } else {
                if intent.contains(.stronglyEmphasized) { runFont = Self.bold(runFont, heavy: false) }
                if intent.contains(.emphasized) { runFont = Self.italic(runFont) }
            }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link { attributes[.link] = link }
            attributes[.font] = runFont
            let start = result.length
            result.append(NSAttributedString(string: string, attributes: attributes))
            if intent.contains(.code), result.length > start {
                // Room after it: its last character's kern. Room before it: the character before's.
                result.addAttribute(.kern, value: room * 2, range: NSRange(location: result.length - 1, length: 1))
                if start > 0 {
                    result.addAttribute(.kern, value: room * 2, range: NSRange(location: start - 1, length: 1))
                }
            }
        }
        return result
    }

    /// `font` in a bold weight (semibold unless `heavy`). A weight trait on a descriptor resolves only for the system
    /// font: an installed family (the user's Geist, say) keeps its regular face that way, so the family's own members are
    /// asked next, then its bold face.
    static func bold(_ font: PlatformFont, heavy: Bool) -> PlatformFont {
        #if os(macOS)
            let descriptor = font.fontDescriptor.addingAttributes([
                .traits: [NSFontDescriptor.TraitKey.weight: heavy ? NSFont.Weight.bold : NSFont.Weight.semibold]
            ])
            if let weighted = NSFont(descriptor: descriptor, size: font.pointSize), weighted.fontName != font.fontName {
                return weighted
            }
            let manager = NSFontManager.shared
            let italic = manager.traits(of: font).contains(.italicFontMask)
            if let family = font.familyName,
                let member = manager.font(
                    withFamily: family, traits: italic ? .italicFontMask : [], weight: heavy ? 9 : 8,
                    size: font.pointSize),
                member.fontName != font.fontName
            {
                return member
            }
            return manager.convert(font, toHaveTrait: .boldFontMask)
        #else
            let descriptor = font.fontDescriptor.addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: heavy ? UIFont.Weight.bold : UIFont.Weight.semibold]
            ])
            let weighted = UIFont(descriptor: descriptor, size: font.pointSize)
            if weighted.fontName != font.fontName { return weighted }
            guard
                let bold = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.traitBold))
            else { return font }
            return UIFont(descriptor: bold, size: font.pointSize)
        #endif
    }

    /// `font` in its italic (or oblique) face: the font manager finds an installed family's, which a symbolic trait on
    /// a descriptor doesn't.
    static func italic(_ font: PlatformFont) -> PlatformFont {
        #if os(macOS)
            let converted = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            if converted.fontName != font.fontName { return converted }
            let descriptor = font.fontDescriptor.withSymbolicTraits(
                font.fontDescriptor.symbolicTraits.union(.italic))
            return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        #else
            guard
                let descriptor = font.fontDescriptor.withSymbolicTraits(
                    font.fontDescriptor.symbolicTraits.union(.traitItalic))
            else { return font }
            return UIFont(descriptor: descriptor, size: font.pointSize)
        #endif
    }

    static func monospacedDigits(_ font: PlatformFont) -> PlatformFont {
        #if os(macOS)
            let descriptor = font.fontDescriptor.addingAttributes([
                .featureSettings: [
                    [
                        NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                        NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector,
                    ]
                ]
            ])
            return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        #else
            let descriptor = font.fontDescriptor.addingAttributes([
                .featureSettings: [
                    [
                        UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
                        UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
                    ]
                ]
            ])
            return UIFont(descriptor: descriptor, size: font.pointSize)
        #endif
    }
}
