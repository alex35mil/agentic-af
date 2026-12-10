import PitonKit
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// The theme's look for code in a native text view, built once per theme and size: the code font, each meaning's color,
/// the gutters' and markers' colors, and the diff bands.
struct CodeStyle: Equatable {
    let theme: Theme
    let typography: Typography
    let size: TextSize
    let font: PlatformFont
    let text: PlatformColor
    let dim: PlatformColor
    let added: PlatformColor
    let removed: PlatformColor
    let addedBand: CGColor
    let removedBand: CGColor
    let syntax: [CodeMeaning: PlatformColor]
    /// Room between lines: the conversation's line spacing, as a `Text` of lines had it.
    let lineSpacing: CGFloat
    /// Room between the gutter's columns and the code.
    let columnGap: CGFloat
    /// One digit of the code font: a gutter holds its widest number.
    let digit: CGFloat
    /// Every line's height: fixed, so a block's height is known from its line count before it's laid out.
    let lineHeight: CGFloat

    @MainActor
    init(theme: Theme, typography: Typography, size: TextSize) {
        self.theme = theme
        self.typography = typography
        self.size = size
        font = typography.platformData(size)
        text = theme.platformColor("color.text.primary")
        dim = theme.platformColor("color.text.tertiary")
        added = theme.platformColor("color.success.fg")
        removed = theme.platformColor("color.danger.fg")
        addedBand = theme.resolvedColor("color.success.fg").copy(alpha: 0.12) ?? .init(gray: 0, alpha: 0)
        removedBand = theme.resolvedColor("color.danger.fg").copy(alpha: 0.12) ?? .init(gray: 0, alpha: 0)
        syntax = Dictionary(
            uniqueKeysWithValues: CodeMeaning.allCases.map { ($0, theme.platformColor("color.syntax.\($0.rawValue)")) })
        lineSpacing = theme.lineSpacing
        columnGap = theme.space.s
        digit = ceil(("0" as NSString).size(withAttributes: [.font: font]).width)
        lineHeight = ceil(font.ascender - font.descender + font.leading)
    }

    /// The height of `lines` lines of code, laid out (`CodeText` gives every line this height and spacing).
    func height(lines: Int) -> CGFloat {
        CGFloat(lines) * lineHeight + CGFloat(max(lines - 1, 0)) * lineSpacing
    }

    static func == (a: CodeStyle, b: CodeStyle) -> Bool {
        a.theme == b.theme && a.typography == b.typography && a.size == b.size
    }

    @MainActor private static var last: CodeStyle?

    /// The style for a theme and size, built once while they stay.
    @MainActor
    static func cached(theme: Theme, typography: Typography, size: TextSize) -> CodeStyle {
        if let last, last.theme == theme, last.typography == typography, last.size == size { return last }
        let style = CodeStyle(theme: theme, typography: typography, size: size)
        last = style
        return style
    }
}

/// Code rows (`CodeRow`) as text for one native text view that doesn't wrap: each line a paragraph, its gutter (line
/// numbers, a diff's marker) and its band drawn beside it (`CodeLineMark`), so a selection and a copy have only the code;
/// a gap ("⋯ 12 unchanged lines") is a dim paragraph a copy leaves out. Pieces of 100 lines, so a file builds once and a
/// change rebuilds from where it starts.
struct CodeText: TextSource {
    let rows: [CodeRow]
    let style: CodeStyle
    /// Room before the gutter.
    let inset: CGFloat
    /// The least width it takes: the view it scrolls in, so a diff's bands reach its edge.
    let minWidth: CGFloat
    /// Room after the longest line.
    let trailing: CGFloat
    /// Room above the first line and below the last, inside the scrolled text.
    var vertical: CGFloat = 0

    var wraps: Bool { false }

    static let chunk = 100

    func pieces(width: CGFloat) -> [TextPiece] {
        let layout = Layout(rows, style: style, inset: inset)
        let count = rows.count
        return stride(from: 0, to: count, by: Self.chunk).map { start in
            let end = min(start + Self.chunk, count)
            let slice = Array(rows[start..<end])
            return TextPiece(key: Key(start: start, rows: slice, last: end == count, layout: layout)) {
                [style] in
                let output = NSMutableAttributedString()
                for (offset, row) in slice.enumerated() {
                    Self.append(row, last: start + offset == count - 1, layout: layout, style: style, to: output)
                }
                return output
            }
        }
    }

    private struct Key: Hashable {
        let start: Int
        let rows: [CodeRow]
        let last: Bool
        let layout: Layout
    }

    /// Where the gutter's columns and the code start.
    private struct Layout: Hashable {
        var old: CGFloat?
        var new: CGFloat?
        var marker: CGFloat?
        var code: CGFloat

        init(_ rows: [CodeRow], style: CodeStyle, inset: CGFloat) {
            var oldDigits = 0
            var newDigits = 0
            var markers = false
            for case .line(let line) in rows {
                switch line.number {
                case .one(let value): oldDigits = max(oldDigits, String(value).count)
                case .pair(let o, let n):
                    oldDigits = max(oldDigits, o.map { String($0).count } ?? 1)
                    newDigits = max(newDigits, n.map { String($0).count } ?? 1)
                case nil: break
                }
                switch line.change {
                case .none: break
                case .added, .removed: markers = true
                }
            }
            var x = inset
            if oldDigits > 0 {
                x += CGFloat(oldDigits) * style.digit
                old = x
                x += style.columnGap
            }
            if newDigits > 0 {
                x += CGFloat(newDigits) * style.digit
                new = x
                x += style.columnGap
            }
            if markers {
                x += style.digit
                marker = x
                x += style.columnGap
            }
            code = x
        }
    }

    private static func append(
        _ row: CodeRow, last: Bool, layout: Layout, style: CodeStyle, to output: NSMutableAttributedString
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.firstLineHeadIndent = layout.code
        paragraph.headIndent = layout.code
        paragraph.lineBreakMode = .byClipping
        paragraph.minimumLineHeight = style.lineHeight
        paragraph.maximumLineHeight = style.lineHeight
        let start = output.length
        switch row {
        case .line(let line):
            paragraph.paragraphSpacing = last ? 0 : style.lineSpacing
            for run in line.runs {
                output.append(
                    NSAttributedString(
                        string: run.text,
                        attributes: [
                            .font: style.font, .foregroundColor: run.meaning.flatMap { style.syntax[$0] } ?? style.text,
                        ]))
            }
            // An empty line keeps its height: a paragraph needs a character for its line.
            if line.runs.allSatisfy(\.text.isEmpty) {
                output.append(NSAttributedString(string: " ", attributes: [.font: style.font, .pitonCopy: ""]))
            }
            if !last { output.append(NSAttributedString(string: "\n", attributes: [.font: style.font])) }
            output.addAttribute(
                .pitonCodeLine, value: mark(line, layout: layout, style: style),
                range: NSRange(location: start, length: 1))
        case .gap(let lines):
            paragraph.firstLineHeadIndent =
                layout.code - (layout.marker.map { _ in style.digit + style.columnGap } ?? 0)
            paragraph.paragraphSpacingBefore = style.lineSpacing / 2
            paragraph.paragraphSpacing = last ? 0 : style.lineSpacing * 1.5
            let label = lines > 0 ? "⋯ \(lines) unchanged \(lines == 1 ? "line" : "lines")" : "⋯"
            output.append(
                NSAttributedString(
                    string: label + (last ? "" : "\n"),
                    attributes: [.font: style.font, .foregroundColor: style.dim, .pitonCopy: ""]))
        }
        output.addAttribute(
            .paragraphStyle, value: paragraph, range: NSRange(location: start, length: output.length - start))
    }

    private static func mark(_ line: CodeLine, layout: Layout, style: CodeStyle) -> CodeLineMark {
        var gutter: [(text: NSAttributedString, trailing: CGFloat)] = []
        func text(_ string: String, _ color: PlatformColor) -> NSAttributedString {
            NSAttributedString(string: string, attributes: [.font: style.font, .foregroundColor: color])
        }
        switch line.number {
        case .one(let value):
            if let old = layout.old { gutter.append((text(String(value), style.dim), old)) }
        case .pair(let o, let n):
            if let old = layout.old, let o { gutter.append((text(String(o), style.dim), old)) }
            if let new = layout.new, let n { gutter.append((text(String(n), style.dim), new)) }
        case nil: break
        }
        let band: CGColor?
        switch line.change {
        case .none: band = nil
        case .added:
            band = style.addedBand
            if let marker = layout.marker { gutter.append((text("+", style.added), marker)) }
        case .removed:
            band = style.removedBand
            if let marker = layout.marker { gutter.append((text("-", style.removed), marker)) }
        }
        return CodeLineMark(gutter: gutter, band: band)
    }
}
