import PitonKit
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// A message's code block drawn natively inside its text view, with no SwiftUI view to host (a hosted SwiftUI view per
/// block made loading history 15% dearer): its panel in the theme's shape, a header with its language and a copy
/// button, a divider, and its code in a text view (`CodeText`) that scrolls sideways. Highlighted when the core answers,
/// as `PitonCode` does; code still streaming stays plain. Its height comes from its line count
/// (`CodeBlockLook.height`), so the message lays it out before it's made.
@MainActor
final class CodeBlockView: PlatformView {
    private let look: CodeBlockLook
    private let label = PlatformLabel()
    private let copy: PlatformButton
    private let scroll: PlatformScrollView
    private let text = TextKitView.make()
    private let state = TextState<CodeText>()
    private var code: MarkdownCode
    private var highlighted: HighlightedCode?
    private var highlighting: Task<Void, Never>?
    private let highlighter: CodeHighlighter
    /// The code's text view's size: as wide as its longest line, as tall as its lines and their room.
    private var fitted = CGSize.zero

    init(code: MarkdownCode, look: CodeBlockLook, highlighter: CodeHighlighter) {
        self.code = code
        self.look = look
        self.highlighter = highlighter
        #if os(macOS)
            scroll = SidewaysScrollView()
            copy = NSButton(title: "", target: nil, action: nil)
        #else
            scroll = UIScrollView()
            copy = UIButton(type: .system)
        #endif
        super.init(frame: .zero)
        build()
        show(code)
    }

    required init?(coder: NSCoder) { fatalError("not from a coder") }

    /// Shows `code`, kept in this view as a streaming block grows.
    func show(_ code: MarkdownCode) {
        let changed = code != self.code
        self.code = code
        // The language as a section label: upper case, tracked.
        let language = NSAttributedString(
            string: (code.language ?? "").uppercased(),
            attributes: [.font: look.label, .foregroundColor: look.dim, .kern: look.tracking])
        #if os(macOS)
            label.attributedStringValue = language
        #else
            label.attributedText = language
        #endif
        if changed { highlighted = nil }
        apply()
        if changed || highlighting == nil { highlight() }
    }

    private func build() {
        #if os(macOS)
            wantsLayer = true
            label.isEditable = false
            label.isBordered = false
            label.drawsBackground = false
            label.font = look.label
            label.textColor = look.dim
            label.lineBreakMode = .byTruncatingTail
            copy.isBordered = false
            copy.bezelStyle = .regularSquare
            copy.setButtonType(.momentaryChange)
            copy.imagePosition = .imageOnly
            showCopied(false)
            copy.target = self
            copy.action = #selector(copyCode)
            scroll.drawsBackground = false
            // No scroll bars, as the conversation has none: with a mouse connected the Mac shows them always, and a
            // bar would take the last line's room. Sideways scrolling is the trackpad's or Shift and the wheel.
            scroll.hasHorizontalScroller = false
            scroll.hasVerticalScroller = false
            scroll.verticalScrollElasticity = .none
            scroll.horizontalScrollElasticity = .allowed
            scroll.documentView = text
        #else
            // Drawn over what's behind it: its panel has rounded corners.
            isOpaque = false
            backgroundColor = .clear
            label.font = look.label
            label.textColor = look.dim
            showCopied(false)
            copy.addTarget(self, action: #selector(copyCode), for: .touchUpInside)
            scroll.showsVerticalScrollIndicator = false
            scroll.showsHorizontalScrollIndicator = false
            scroll.alwaysBounceVertical = false
            scroll.addSubview(text)
        #endif
        text.configure()
        addSubview(label)
        addSubview(copy)
        addSubview(scroll)
    }

    /// Puts the code (highlighted or plain) into the text view, sized to its lines.
    private func apply() {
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
        #if os(iOS)
            scroll.contentSize = text.frame.size
        #endif
        setNeedsLayoutCompat()
    }

    private func highlight() {
        highlighting?.cancel()
        let code = code
        guard code.closed else {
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

    @objc private func copyCode() {
        Pasteboard.copy(code.code)
        showCopied(true)
        copied?.cancel()
        copied = Task { [weak self, look] in
            try? await Task.sleep(for: .seconds(look.toast))
            guard !Task.isCancelled else { return }
            self?.showCopied(false)
        }
    }

    /// The copy button's symbol, as `PitonCopyButton` draws it: the copy symbol, fainter than the dim color, or a check in
    /// the success color once copied.
    private func showCopied(_ done: Bool) {
        let name = done ? "checkmark" : "square.on.square"
        let color = done ? look.success : look.dim.withAlphaComponent(0.55)
        let label = done ? "Copied" : "Copy code"
        #if os(macOS)
            let configuration = NSImage.SymbolConfiguration(pointSize: look.label.pointSize, weight: .regular)
                .applying(.init(paletteColors: [color]))
            copy.image = NSImage(systemSymbolName: name, accessibilityDescription: label)?
                .withSymbolConfiguration(configuration)
            copy.toolTip = label
        #else
            let configuration = UIImage.SymbolConfiguration(pointSize: look.label.pointSize)
            copy.setImage(
                UIImage(systemName: name, withConfiguration: configuration)?.withTintColor(
                    color, renderingMode: .alwaysOriginal), for: .normal)
            copy.accessibilityLabel = label
        #endif
    }

    private var copied: Task<Void, Never>?

    private func setNeedsLayoutCompat() {
        #if os(macOS)
            needsLayout = true
        #else
            setNeedsLayout()
        #endif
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

        /// Scrolling up and down belongs to the conversation; sideways, to the code.
        override func scrollWheel(with event: NSEvent) {
            if abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) {
                nextResponder?.scrollWheel(with: event)
            } else {
                scroll.scrollWheel(with: event)
            }
        }

        /// The code's own scroll view: sideways only. A vertical scroll goes on to the conversation, so it never moves
        /// the code up or down inside its block (which left a block looking empty, or its code without its room above).
        final class SidewaysScrollView: NSScrollView {
            override func scrollWheel(with event: NSEvent) {
                if abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) {
                    nextResponder?.scrollWheel(with: event)
                } else {
                    super.scrollWheel(with: event)
                }
            }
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
        let header = look.header
        let glyph = look.label.pointSize + 8
        let line = ceil(look.label.ascender - look.label.descender + look.label.leading)
        label.frame = CGRect(
            x: look.pad, y: (header - line) / 2, width: max(bounds.width - look.pad * 2 - glyph, 0), height: line)
        copy.frame = CGRect(
            x: bounds.width - look.pad - glyph + 4, y: (header - glyph) / 2, width: glyph, height: glyph)
        let top = header + look.border
        scroll.frame = CGRect(x: 0, y: top, width: bounds.width, height: max(bounds.height - top, 0))
        let width = max(fitted.width, bounds.width)
        if text.frame.width != width {
            text.frame = CGRect(x: 0, y: 0, width: width, height: text.frame.height)
            #if os(iOS)
                scroll.contentSize = text.frame.size
            #endif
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
        code = CodeStyle.cached(theme: theme, typography: typography, size: .footnote)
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
        header = theme.length("font.label.size") + theme.space.xs * 2 + 8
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

#if os(macOS)
    typealias PlatformLabel = NSTextField
    typealias PlatformButton = NSButton
    typealias PlatformScrollView = NSScrollView
#else
    typealias PlatformLabel = UILabel
    typealias PlatformButton = UIButton
    typealias PlatformScrollView = UIScrollView
#endif
