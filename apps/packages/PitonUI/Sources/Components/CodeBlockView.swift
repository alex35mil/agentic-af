import PitonKit
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// A message's code block drawn natively inside its text view, with no SwiftUI view to host (a hosted SwiftUI view per
/// block made loading history 15% dearer): its panel in the theme's shape, a header (`BlockHeader`) with its language,
/// an optional note, and a copy button, a divider, and its code (`CodeBody`). Its height comes from its line count
/// (`CodeBlockLook.height`), so the message lays it out before it's made.
@MainActor
final class CodeBlockView: PlatformView, EmbeddedBlockView {
    private var look: CodeBlockLook
    private let header: BlockHeader
    private let body: CodeBody
    private var code: MarkdownCode

    init(code: MarkdownCode, note: String? = nil, look: CodeBlockLook, highlighter: CodeHighlighter) {
        self.code = code
        self.look = look
        header = BlockHeader(look: look)
        body = CodeBody(look: look, highlighter: highlighter)
        super.init(frame: .zero)
        #if os(macOS)
            wantsLayer = true
        #else
            // Drawn over what's behind it: its panel has rounded corners.
            isOpaque = false
            backgroundColor = .clear
        #endif
        addSubview(header)
        addSubview(body)
        show(code, note: note, look: look)
    }

    required init?(coder: NSCoder) { fatalError("not from a coder") }

    /// Shows `code`, kept in this view as a streaming block grows; `note` follows its language (why a diagram shows as
    /// code). `look` is the theme's now: a new one (the theme changed) redraws the panel, the header, and the code.
    func show(_ code: MarkdownCode, note: String? = nil, look: CodeBlockLook) {
        self.code = code
        if look != self.look {
            self.look = look
            setNeedsDisplayCompat()
            setNeedsLayoutCompat()
        }
        header.show(
            title: code.language ?? "", note: note,
            actions: [.init(kind: .copy(label: "Copy code", text: { [weak self] in self?.code.code ?? "" }))],
            look: look)
        body.show(code, look: look)
    }

    #if os(macOS)
        override var isFlipped: Bool { true }

        override func layout() {
            super.layout()
            place()
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            look.drawPanel(in: bounds, context: context)
        }

        /// Scrolling up and down belongs to the conversation; sideways, to the code (over the header too).
        override func scrollWheel(with event: NSEvent) {
            body.scrollWheel(with: event)
        }
    #else
        override func layoutSubviews() {
            super.layoutSubviews()
            place()
        }

        override func draw(_ rect: CGRect) {
            guard let context = UIGraphicsGetCurrentContext() else { return }
            look.drawPanel(in: bounds, context: context)
        }
    #endif

    private func place() {
        header.frame = CGRect(x: 0, y: 0, width: bounds.width, height: look.header)
        let top = look.header + look.border
        body.frame = CGRect(x: 0, y: top, width: bounds.width, height: max(bounds.height - top, 0))
    }
}

/// A block's code under its header (a code block's, a diagram's source): a text view (`CodeText`) that scrolls
/// sideways, as wide as its longest line. Highlighted when the core answers, as `PitonCode` is; code still streaming
/// stays plain.
@MainActor
final class CodeBody: PlatformView {
    private var look: CodeBlockLook
    private let scroll = SidewaysScroll.make()
    private let text = TextKitView.make()
    private let state = TextState<CodeText>()
    private var code: MarkdownCode?
    private var highlighted: HighlightedCode?
    private var highlighting: Task<Void, Never>?
    private let highlighter: CodeHighlighter
    /// The code's text view's size: as wide as its longest line, as tall as its lines and their room.
    private var fitted = CGSize.zero

    init(look: CodeBlockLook, highlighter: CodeHighlighter) {
        self.look = look
        self.highlighter = highlighter
        super.init(frame: .zero)
        #if os(iOS)
            isOpaque = false
            backgroundColor = .clear
        #endif
        SidewaysScroll.hold(text, in: scroll)
        text.configure()
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("not from a coder") }

    /// Shows `code` in `look`, highlighting it once it's closed. A new look (the theme changed) sets the code again in
    /// its fonts and colors.
    func show(_ code: MarkdownCode, look: CodeBlockLook) {
        let changed = code != self.code
        self.code = code
        self.look = look
        if changed { highlighted = nil }
        apply()
        if changed || highlighting == nil { highlight() }
    }

    /// Puts the code (highlighted or plain) into the text view, sized to its lines.
    private func apply() {
        guard let code else { return }
        let rows: [CodeRow] =
            if let highlighted { CodeRow.lines(highlighted) } else {
                code.code.split(separator: "\n", omittingEmptySubsequences: false).map {
                    .line(CodeLine(runs: [CodeRun(text: String($0))], number: nil, change: .none))
                }
            }
        let source = CodeText(
            rows: rows, style: look.code, inset: look.pad, minWidth: 0, trailing: look.pad, vertical: look.pad)
        // Its whole size, room above and below included (the state keeps the text's own).
        let size = state.size(source, proposal: .unspecified, view: text) ?? .zero
        fitted = size
        text.frame = CGRect(x: 0, y: 0, width: max(size.width, bounds.width), height: size.height)
        SidewaysScroll.fit(scroll, to: text.frame.size)
        setNeedsLayoutCompat()
    }

    private func highlight() {
        highlighting?.cancel()
        guard let code, code.closed else {
            highlighting = nil
            return
        }
        highlighting = Task { [weak self, highlighter] in
            let result: HighlightedCode?
            if let kept = await highlighter.cached(code.language, code.code) {
                result = kept
            } else {
                result = try? await highlighter.highlight(code.language, code.code)
            }
            guard let self, !Task.isCancelled, self.code == code, let result else { return }
            self.highlighted = result
            self.apply()
        }
    }

    #if os(macOS)
        override var isFlipped: Bool { true }

        override func layout() {
            super.layout()
            place()
        }

        /// Scrolling up and down belongs to the conversation; sideways, to the code.
        override func scrollWheel(with event: NSEvent) {
            SidewaysScroll.route(event, from: self, to: scroll)
        }
    #else
        override func layoutSubviews() {
            super.layoutSubviews()
            place()
        }
    #endif

    private func place() {
        scroll.frame = bounds
        let width = max(fitted.width, bounds.width)
        if text.frame.width != width {
            text.frame = CGRect(x: 0, y: 0, width: width, height: text.frame.height)
            SidewaysScroll.fit(scroll, to: text.frame.size)
        }
    }
}

/// What a code block draws with, built once per theme: its fonts, colors, and room, and its panel.
struct CodeBlockLook: Equatable {
    let theme: Theme
    let code: CodeStyle
    let label: PlatformFont
    /// The section label's letter spacing.
    let tracking: CGFloat
    let dim: PlatformColor
    let success: PlatformColor
    /// How long the copy button shows its check (the toast's duration).
    let toast: Double
    let fill: CGColor
    let line: CGColor
    let border: CGFloat
    /// The theme's panel corners, as `MarkdownCodeView` had them (`.m`).
    let shape: PitonShape
    /// Room around the code and the header's contents (the theme's `.roomy` inset).
    let pad: CGFloat
    let header: CGFloat

    @MainActor
    init(theme: Theme, typography: Typography) {
        self.theme = theme
        code = CodeStyle.cached(theme: theme, typography: typography, size: .conversationCode(.text))
        label = typography.platformData(.label)
        tracking = theme.labelTracking
        dim = theme.platformColor("color.text.tertiary")
        success = theme.platformColor("color.success.fg")
        toast = theme.number("toast.duration")
        fill = theme.resolvedColor("color.surface.base")
        line = theme.resolvedColor("color.border")
        border = theme.borderWidth
        shape = PitonShape(.m, in: theme)
        pad = theme.space.m
        header = typography.points(.label) + theme.space.xs * 2 + 8
    }

    static func == (a: CodeBlockLook, b: CodeBlockLook) -> Bool { a.theme == b.theme && a.code == b.code }

    /// A block's height: its header, the divider, and its lines with room above and below.
    func height(_ code: MarkdownCode) -> CGFloat {
        let lines = code.code.split(separator: "\n", omittingEmptySubsequences: false).count
        return ceil(header + border + self.code.height(lines: lines) + pad * 2)
    }

    /// Its panel: the theme's shape filled with the base color, outlined, with the divider under the header. The divider
    /// stops inside the outline: the line color is translucent, so a crossing would draw darker.
    func drawPanel(in rect: CGRect, context: CGContext) {
        let path = shape.inset(by: border / 2).path(in: rect).cgPath
        context.addPath(path)
        context.setFillColor(fill)
        context.fillPath()
        context.addPath(path)
        context.setStrokeColor(line)
        context.setLineWidth(border)
        context.strokePath()
        context.setFillColor(line)
        context.fill(
            CGRect(x: rect.minX + border, y: rect.minY + header, width: max(rect.width - border * 2, 0), height: border)
        )
    }
}
