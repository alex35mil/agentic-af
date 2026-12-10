import Mermaid
import PitonKit
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// A message's Mermaid diagram drawn natively inside its text view, as a code block is (`CodeBlockView`): the code
/// block's panel, a header (`BlockHeader`) with `MERMAID`, a toggle between the diagram and its source, an expand button
/// (the window's Inspector), and a copy of its source, a divider, and its page: the diagram at its natural size, scrolling sideways
/// when it's wider than the message, or its source as a code block's code (`CodeBody`). Laid out once per source and
/// look (`DiagramLook`); drawn into its own layer when shown, not on every redraw. Its height comes from the page
/// (`DiagramBlockView.height`), so the message lays it out before it's made. A click on the drawing opens it in the
/// Inspector too (`ClickableCanvas`). The page is the message's state
/// (`PitonMarkdown`), which rebuilds the block when it changes.
@MainActor
final class DiagramBlockView: PlatformView, EmbeddedBlockView {
    /// What its header's actions do: open the Inspector, and show a page (the message's state).
    struct Actions {
        let open: OpenInspector
        let show: @MainActor (MarkdownDiagram.Page) -> Void
    }

    private var look: CodeBlockLook
    private let header: BlockHeader
    private let scroll = SidewaysScroll.make()
    private let canvas = ClickableCanvas()
    private let code: CodeBody
    private var diagram: MarkdownDiagram
    private var page: MarkdownDiagram.Page
    private let actions: Actions

    init(
        diagram: MarkdownDiagram, drawn: MermaidDiagram, page: MarkdownDiagram.Page, look: CodeBlockLook,
        highlighter: CodeHighlighter, actions: Actions
    ) {
        self.diagram = diagram
        self.page = page
        self.look = look
        self.actions = actions
        header = BlockHeader(look: look)
        code = CodeBody(look: look, highlighter: highlighter)
        super.init(frame: .zero)
        #if os(macOS)
            wantsLayer = true
        #else
            isOpaque = false
            backgroundColor = .clear
        #endif
        SidewaysScroll.hold(canvas, in: scroll)
        // A click (a tap) on the drawing opens it in the Inspector, as the expand button does.
        canvas.click = { [weak self] in
            guard let self else { return }
            self.actions.open(.diagram(self.diagram, .drawing))
        }
        addSubview(header)
        addSubview(scroll)
        addSubview(code)
        show(diagram, drawn: drawn, page: page, look: look)
    }

    required init?(coder: NSCoder) { fatalError("not from a coder") }

    /// Shows `diagram`, laid out as `drawn`, on `page`, in `look`: a new one (the theme changed) redraws the panel and
    /// the header, and `drawn` is already laid out in the new theme's colors.
    func show(_ diagram: MarkdownDiagram, drawn: MermaidDiagram, page: MarkdownDiagram.Page, look: CodeBlockLook) {
        self.diagram = diagram
        self.page = page
        if look != self.look {
            self.look = look
            setNeedsDisplayCompat()
            setNeedsLayoutCompat()
        }
        let show = actions.show
        // One toggle: the other page's symbol and name.
        let toggle: BlockHeader.Action =
            switch page {
            case .drawing:
                .init(
                    kind: .run(symbol: "chevron.left.forwardslash.chevron.right", label: "Show source") {
                        show(.source)
                    })
            case .source:
                .init(kind: .run(symbol: "flowchart", label: "Show diagram") { show(.drawing) })
            }
        header.show(
            title: "Mermaid", note: nil,
            actions: [
                toggle,
                .init(
                    kind: .run(symbol: "arrow.up.left.and.arrow.down.right", label: "Open in Inspector") {
                        [weak self] in
                        guard let self else { return }
                        // On the page it shows here.
                        self.actions.open(.diagram(self.diagram, self.page))
                    }),
                .init(kind: .copy(label: "Copy diagram source", text: { [weak self] in self?.diagram.source ?? "" })),
            ],
            look: look)
        canvas.show(drawn)
        code.show(Self.source(diagram), look: look)
        switch page {
        case .drawing:
            scroll.isHidden = false
            code.isHidden = true
        case .source:
            scroll.isHidden = true
            code.isHidden = false
        }
        layoutCanvas()
    }

    /// The source as a code block's code.
    private static func source(_ diagram: MarkdownDiagram) -> MarkdownCode {
        MarkdownCode(language: "mermaid", code: diagram.source, closed: true)
    }

    /// A diagram block's height on `page`: its header, the divider, and the diagram with room above and below, or its
    /// source's lines as a code block's.
    static func height(
        _ diagram: MarkdownDiagram, drawn: MermaidDiagram, page: MarkdownDiagram.Page, look: CodeBlockLook
    ) -> CGFloat {
        switch page {
        case .drawing: ceil(look.header + look.border + drawn.size.height + look.pad * 2)
        case .source: look.height(source(diagram))
        }
    }

    private func layoutCanvas() {
        let size = canvas.diagram?.size ?? .zero
        let width = max(size.width + look.pad * 2, bounds.width)
        canvas.frame = CGRect(x: 0, y: 0, width: width, height: size.height + look.pad * 2)
        canvas.inset = look.pad
        SidewaysScroll.fit(scroll, to: canvas.frame.size)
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

        override func scrollWheel(with event: NSEvent) {
            switch page {
            case .drawing: SidewaysScroll.route(event, from: self, to: scroll)
            case .source: code.scrollWheel(with: event)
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
        header.frame = CGRect(x: 0, y: 0, width: bounds.width, height: look.header)
        let top = look.header + look.border
        let body = CGRect(x: 0, y: top, width: bounds.width, height: max(bounds.height - top, 0))
        scroll.frame = body
        code.frame = body
        layoutCanvas()
    }
}

/// A message's diagram drawing that opens on a click (a tap on iOS): `click` runs when the mouse comes up where it went
/// down, so a drag (or a swipe) never opens it. A pointing hand over it on the Mac (`PointerCursor`: the message's text
/// view, which sets the pointer over everything in it, asks). A drag is still the text's, as it was
/// before the drawing took clicks: once the mouse moves past a click, the mouse-down goes on up the responder chain (to
/// the message's text view, which starts its selection from there).
@MainActor
final class ClickableCanvas: DiagramCanvas {
    var click: (() -> Void)?

    #if os(macOS)
        /// The mouse-down being held back while it may still be a click.
        private var down: NSEvent?

        override func mouseDown(with event: NSEvent) {
            down = event
        }

        override func mouseDragged(with event: NSEvent) {
            guard let down, !Self.isClick(from: down.locationInWindow, to: event.locationInWindow) else { return }
            // A drag: the held mouse-down goes on, as NSView's default would have sent it (the text view tracks the rest).
            self.down = nil
            nextResponder?.mouseDown(with: down)
        }

        override func mouseUp(with event: NSEvent) {
            defer { down = nil }
            guard let down, Self.isClick(from: down.locationInWindow, to: event.locationInWindow) else { return }
            click?()
        }
    #else
        override init() {
            super.init()
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) { fatalError("not from a coder") }

        @objc private func tapped() { click?() }
    #endif

    /// A mouse-up this close to its mouse-down is a click, not a drag.
    static func isClick(from down: CGPoint, to up: CGPoint) -> Bool {
        abs(up.x - down.x) <= 4 && abs(up.y - down.y) <= 4
    }
}

#if os(macOS)
    extension ClickableCanvas: PointerCursor {
        var pointerCursor: NSCursor { .pointingHand }
    }
#endif

/// A laid-out diagram drawn at its natural size, `inset` from its edges: drawn once into its layer and kept until the
/// diagram changes or the view resizes, as a view's layer keeps what it drew. Also the Inspector's.
@MainActor
class DiagramCanvas: PlatformView {
    private(set) var diagram: MermaidDiagram?
    var inset: CGFloat = 0 {
        didSet { if inset != oldValue { setNeedsDisplayCompat() } }
    }

    init() {
        super.init(frame: .zero)
        #if os(macOS)
            wantsLayer = true
            layerContentsRedrawPolicy = .onSetNeedsDisplay
        #else
            isOpaque = false
            backgroundColor = .clear
            contentMode = .redraw
        #endif
    }

    required init?(coder: NSCoder) { fatalError("not from a coder") }

    func show(_ diagram: MermaidDiagram) {
        self.diagram = diagram
        setNeedsDisplayCompat()
    }

    #if os(macOS)
        override var isFlipped: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            render(context)
        }
    #else
        override func draw(_ rect: CGRect) {
            guard let context = UIGraphicsGetCurrentContext() else { return }
            render(context)
        }
    #endif

    private func render(_ context: CGContext) {
        guard let diagram else { return }
        context.saveGState()
        context.translateBy(x: inset, y: inset)
        diagram.draw(in: context)
        context.restoreGState()
    }
}
