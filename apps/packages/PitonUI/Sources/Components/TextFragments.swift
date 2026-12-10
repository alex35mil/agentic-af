import CoreText
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// What `PitonTextView` draws besides the glyphs, marked on its text: inline code's fills, and each paragraph's
/// decoration (a list marker or task box, quote bars, a rule, a table row's lines). Drawn by `DecoratedFragment`, never
/// as characters, so a copy has only the text as written. Colors are resolved for the theme's palette when the text is
/// built (`Theme.resolvedColor`): the window is forced to that palette's appearance, and a theme change rebuilds the
/// text.
extension NSAttributedString.Key {
    /// Inline code: its fill (`InlineCodeMark`).
    static let pitonInlineCode = NSAttributedString.Key("piton.inline-code")
    /// A paragraph's decoration (`ParagraphDecoration`), on its first character.
    static let pitonParagraph = NSAttributedString.Key("piton.paragraph")
    /// What a copy gives for this character instead of itself: an embedded block's text (a code block's code).
    static let pitonCopy = NSAttributedString.Key("piton.copy")
    /// A code line's gutter and band (`CodeLineMark`), on its first character.
    static let pitonCodeLine = NSAttributedString.Key("piton.code-line")
}

/// A code line's gutter and band, drawn in the room the line's head indent leaves: its numbers right-aligned in their
/// columns, its diff marker, and its change's band across the whole line. Never part of the text, so a selection and a
/// copy have only the code.
final class CodeLineMark: NSObject, @unchecked Sendable {
    /// Text drawn in the gutter, each right-aligned at its trailing edge.
    let gutter: [(text: NSAttributedString, trailing: CGFloat)]
    /// The band behind the line: from the container's leading edge, as wide as the view.
    let band: CGColor?

    init(gutter: [(text: NSAttributedString, trailing: CGFloat)], band: CGColor?) {
        self.gutter = gutter
        self.band = band
    }
}

/// Inline code's fill: a rounded shape from `room` before its first character to `room` after its last (the room is
/// kerning on the characters around it), over the code font's height.
final class InlineCodeMark: NSObject, @unchecked Sendable {
    let fill: CGColor
    let radius: CGFloat
    let room: CGFloat
    let ascent: CGFloat
    let descent: CGFloat

    init(fill: CGColor, radius: CGFloat, room: CGFloat, font: PlatformFont) {
        self.fill = fill
        self.radius = radius
        self.room = room
        ascent = font.ascender
        descent = -font.descender
    }
}

/// What a paragraph draws around its text.
final class ParagraphDecoration: NSObject, @unchecked Sendable {
    /// A list item's marker, in the gutter before its first line: its trailing edge at `trailing`.
    enum Marker {
        case text(NSAttributedString, trailing: CGFloat)
        /// A task box: its leading edge at `x`, `size` square, checked or not.
        case box(done: Bool, x: CGFloat, size: CGFloat, stroke: CGColor, fill: CGColor, check: CGColor)
    }

    /// A table row's share of the table's outline, from `x` for `width`: its piece of the outline (the theme's corners at
    /// the first row's top and the last row's bottom), a separator above it unless it's first, and the lines between its
    /// columns. Each line is drawn once, so a translucent line color has no darker crossings: a column line stops at the
    /// separator above it and the outline's edges. `pad` is the room between a line and the row's text.
    struct TableRow {
        let x: CGFloat
        let width: CGFloat
        /// The lines between columns: each one's leading edge, from `x`.
        let columns: [CGFloat]
        let first: Bool
        let last: Bool
        let pad: CGFloat
        /// The row's line spacing: TextKit 2 puts it above the line (checked in a probe), inside the row.
        let lineSpacing: CGFloat
        /// The outline's shape: the theme's panel corners.
        let shape: PitonShape
    }

    let marker: Marker?
    /// Quote bars' leading edges, one per quote level, outermost first.
    let bars: [CGFloat]
    /// How many of the bars, outermost first, continue from the paragraph before (this isn't their quote's first).
    var joined = 0
    /// A rule's leading edge: it runs from there to the container's end.
    let rule: CGFloat?
    let table: TableRow?
    /// The color of bars, rules, and table lines, and their width.
    let line: CGColor
    let lineWidth: CGFloat
    let barWidth: CGFloat

    init(
        marker: Marker? = nil, bars: [CGFloat] = [], rule: CGFloat? = nil, table: TableRow? = nil, line: CGColor,
        lineWidth: CGFloat, barWidth: CGFloat
    ) {
        self.marker = marker
        self.bars = bars
        self.rule = rule
        self.table = table
        self.line = line
        self.lineWidth = lineWidth
        self.barWidth = barWidth
    }
}

/// A paragraph's layout, drawing its decoration and inline code's fills behind its text.
final class DecoratedFragment: NSTextLayoutFragment, @unchecked Sendable {
    private var paragraph: NSAttributedString? { (textElement as? NSTextParagraph)?.attributedString }

    /// Wide enough for what it draws outside its glyphs: markers and bars in the indent, fills' room, rules and table
    /// lines across the container, and a first table row's top line in the room above it.
    override var renderingSurfaceBounds: CGRect {
        let width = textLayoutManager?.textContainer?.size.width ?? layoutFragmentFrame.width
        let frame = CGRect(x: -layoutFragmentFrame.minX, y: 0, width: width, height: layoutFragmentFrame.height)
        return super.renderingSurfaceBounds.union(frame.insetBy(dx: -8, dy: -32))
    }

    override func draw(at point: CGPoint, in context: CGContext) {
        if let paragraph, paragraph.length > 0 {
            context.saveGState()
            if let decoration = paragraph.attribute(.pitonParagraph, at: 0, effectiveRange: nil)
                as? ParagraphDecoration
            {
                decorate(decoration, at: point, in: context)
            }
            fillCode(paragraph, at: point, in: context)
            if let mark = paragraph.attribute(.pitonCodeLine, at: 0, effectiveRange: nil) as? CodeLineMark {
                drawCodeLine(mark, at: point, in: context)
            }
            context.restoreGState()
        }
        super.draw(at: point, in: context)
    }

    /// The fragment's text lines' extent: the first line's top to the last line's bottom.
    private var textBounds: (top: CGFloat, bottom: CGFloat) {
        let lines = textLineFragments
        guard let first = lines.first, let last = lines.last else { return (0, layoutFragmentFrame.height) }
        return (first.typographicBounds.minY, last.typographicBounds.maxY)
    }

    private func decorate(_ decoration: ParagraphDecoration, at point: CGPoint, in context: CGContext) {
        // The container's leading edge, in the fragment's drawing space.
        let origin = point.x - layoutFragmentFrame.minX
        let width = textLayoutManager?.textContainer?.size.width ?? layoutFragmentFrame.width
        let (top, bottom) = textBounds
        context.setFillColor(decoration.line)
        // A quote's bar runs on through the room between its paragraphs: each paragraph after the quote's first draws
        // its bar from the top of its fragment, the room above it included.
        for (level, bar) in decoration.bars.enumerated() {
            let joined = level < decoration.joined
            let from = joined ? 0 : top
            context.fill(
                CGRect(x: origin + bar, y: point.y + from, width: decoration.barWidth, height: bottom - from))
        }
        if let rule = decoration.rule {
            let y = point.y + (top + bottom) / 2 - decoration.lineWidth / 2
            context.fill(CGRect(x: origin + rule, y: y, width: width - rule, height: decoration.lineWidth))
        }
        if let row = decoration.table {
            let x = origin + row.x
            // From its line spacing and `pad` above its text to the fragment's end, past the room below, so each row's
            // top line meets the one before's end. A wide table's own text view leaves room above its first row.
            let rowTop = point.y + top - row.pad - row.lineSpacing
            let rowBottom = point.y + max(layoutFragmentFrame.height, bottom + row.pad)
            let w = decoration.lineWidth
            if !row.first {
                context.fill(CGRect(x: x + w, y: rowTop, width: row.width - 2 * w, height: w))
            }
            // From below the separator above (or the outline's top) to the row's end, where the next row's separator, or
            // the outline's bottom, takes over.
            let columnTop = rowTop + w
            let columnBottom = row.last ? rowBottom - w : rowBottom
            for column in row.columns {
                context.fill(CGRect(x: x + column, y: columnTop, width: w, height: max(columnBottom - columnTop, 0)))
            }
            // The outline as one shape, the whole table tall (its corners need it), clipped to this row: a table
            // shorter than its corners' room isn't one.
            let reach: CGFloat = 10_000
            let outline = CGRect(
                x: x, y: row.first ? rowTop : rowTop - reach, width: row.width,
                height: (row.last ? rowBottom : rowBottom + reach) - (row.first ? rowTop : rowTop - reach))
            context.saveGState()
            context.clip(to: CGRect(x: x - w, y: rowTop, width: row.width + 2 * w, height: rowBottom - rowTop))
            context.addPath(row.shape.inset(by: w / 2).path(in: outline).cgPath)
            context.setStrokeColor(decoration.line)
            context.setLineWidth(w)
            context.strokePath()
            context.restoreGState()
        }
        if let marker = decoration.marker, let line = textLineFragments.first {
            let baseline = point.y + line.typographicBounds.minY + line.glyphOrigin.y
            switch marker {
            case .text(let text, let trailing):
                let ctLine = CTLineCreateWithAttributedString(text)
                let width = CTLineGetTypographicBounds(ctLine, nil, nil, nil)
                context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                context.textPosition = CGPoint(x: origin + trailing - width, y: baseline)
                CTLineDraw(ctLine, context)
            case .box(let done, let x, let size, let stroke, let fill, let check):
                let font =
                    line.attributedString.attribute(.font, at: line.characterRange.location, effectiveRange: nil)
                    as? PlatformFont
                let center = baseline - (font.map { $0.xHeight / 2 } ?? size / 2)
                let rect = CGRect(x: origin + x, y: center - size / 2, width: size, height: size)
                let path = CGPath(roundedRect: rect, cornerWidth: size * 0.2, cornerHeight: size * 0.2, transform: nil)
                if done {
                    context.addPath(path)
                    context.setFillColor(fill)
                    context.fillPath()
                    let mark = CGMutablePath()
                    mark.move(to: CGPoint(x: rect.minX + size * 0.25, y: rect.midY))
                    mark.addLine(to: CGPoint(x: rect.minX + size * 0.43, y: rect.maxY - size * 0.28))
                    mark.addLine(to: CGPoint(x: rect.maxX - size * 0.22, y: rect.minY + size * 0.28))
                    context.addPath(mark)
                    context.setStrokeColor(check)
                    context.setLineWidth(max(1, size * 0.12))
                    context.setLineCap(.round)
                    context.setLineJoin(.round)
                    context.strokePath()
                } else {
                    context.addPath(path.copy(strokingWithWidth: 1, lineCap: .butt, lineJoin: .miter, miterLimit: 1))
                    context.setFillColor(stroke)
                    context.fillPath()
                }
            }
        }
    }

    /// A code line's band, as tall as the line's fragment and as wide as the container (the view's width: bands meet
    /// with no gap), and its gutter.
    private func drawCodeLine(_ mark: CodeLineMark, at point: CGPoint, in context: CGContext) {
        let origin = point.x - layoutFragmentFrame.minX
        if let band = mark.band {
            let width = textLayoutManager?.textContainer?.size.width ?? layoutFragmentFrame.width
            context.setFillColor(band)
            context.fill(CGRect(x: origin, y: point.y, width: width, height: layoutFragmentFrame.height))
        }
        guard let line = textLineFragments.first else { return }
        let baseline = point.y + line.typographicBounds.minY + line.glyphOrigin.y
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for (text, trailing) in mark.gutter {
            let ctLine = CTLineCreateWithAttributedString(text)
            let width = CTLineGetTypographicBounds(ctLine, nil, nil, nil)
            context.textPosition = CGPoint(x: origin + trailing - width, y: baseline)
            CTLineDraw(ctLine, context)
        }
    }

    private static func width(_ text: NSAttributedString) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(text), nil, nil, nil))
    }

    /// One fill per stretch of inline code on a line.
    private func fillCode(_ paragraph: NSAttributedString, at point: CGPoint, in context: CGContext) {
        var found = false
        paragraph.enumerateAttribute(
            .pitonInlineCode, in: NSRange(location: 0, length: paragraph.length), options: []
        ) { value, _, stop in
            if value != nil {
                found = true
                stop.pointee = true
            }
        }
        guard found else { return }
        for line in textLineFragments {
            let range = line.characterRange
            let baseline = line.typographicBounds.minY + line.glyphOrigin.y
            line.attributedString.enumerateAttribute(.pitonInlineCode, in: range, options: []) { value, run, _ in
                guard let mark = value as? InlineCodeMark, run.length > 0 else { return }
                // The code's own glyphs, one room out on each side: from its first glyph, as wide as the code without
                // its kern. A character after a kerned one on the same line is reported half that kern early, except
                // after a tab (checked in a probe against the glyphs' own positions: single characters, two spans on a
                // line, after a tab, at a line's start, wrapped), so that half is added back.
                let text = line.attributedString
                let code = NSMutableAttributedString(attributedString: text.attributedSubstring(from: run))
                code.removeAttribute(.kern, range: NSRange(location: 0, length: code.length))
                let width = Self.width(code)
                let before = run.location - 1
                let early: CGFloat =
                    if before >= range.location, (text.string as NSString).character(at: before) != 9,
                        let kern = text.attribute(.kern, at: before, effectiveRange: nil) as? CGFloat
                    {
                        kern / 2
                    } else {
                        0
                    }
                let start = line.locationForCharacter(at: run.location).x + early
                let rect = CGRect(
                    x: point.x + line.typographicBounds.minX + start - mark.room,
                    y: point.y + baseline - mark.ascent,
                    width: width + mark.room * 2,
                    height: mark.ascent + mark.descent)
                context.addPath(
                    CGPath(
                        roundedRect: rect, cornerWidth: min(mark.radius, rect.height / 2),
                        cornerHeight: min(mark.radius, rect.height / 2), transform: nil))
                context.setFillColor(mark.fill)
                context.fillPath()
            }
        }
    }
}

/// Gives every paragraph a `DecoratedFragment`. Stateless: one serves every text view.
final class DecoratingLayout: NSObject, NSTextLayoutManagerDelegate, @unchecked Sendable {
    static let shared = DecoratingLayout()

    func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager, textLayoutFragmentFor location: any NSTextLocation,
        in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        DecoratedFragment(textElement: textElement, range: textElement.elementRange)
    }
}
