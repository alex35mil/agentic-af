import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

// The parts a block embedded in a message's text shares (`CodeBlockView`, `DiagramBlockView`): its header, its
// sideways scrolling, and marking a view to draw or lay out again.

#if os(macOS)
    typealias PlatformLabel = NSTextField
    typealias PlatformButton = NSButton
    typealias PlatformScrollView = NSScrollView
#else
    typealias PlatformLabel = UILabel
    typealias PlatformButton = UIButton
    typealias PlatformScrollView = UIScrollView
#endif

extension PlatformView {
    /// Marks the view to draw again, on either platform.
    func setNeedsDisplayCompat() {
        #if os(macOS)
            needsDisplay = true
        #else
            setNeedsDisplay()
        #endif
    }

    /// Marks the view to lay out again, on either platform.
    func setNeedsLayoutCompat() {
        #if os(macOS)
            needsLayout = true
        #else
            setNeedsLayout()
        #endif
    }
}

/// A block's own scroll view: sideways only, its contents as wide as they draw. Up and down belong to the conversation,
/// so a vertical scroll goes on to it and never moves the contents inside their block (which left a block looking empty,
/// or its contents without their room above). No scroll bars, as the conversation has none: with a mouse connected the
/// Mac shows them always, and a bar would take the last line's room. Sideways scrolling is the trackpad's, Shift and the
/// wheel, or a drag on touch.
@MainActor
enum SidewaysScroll {
    static func make() -> PlatformScrollView {
        #if os(macOS)
            let scroll = Sideways()
            scroll.drawsBackground = false
            scroll.hasHorizontalScroller = false
            scroll.hasVerticalScroller = false
            scroll.verticalScrollElasticity = .none
            scroll.horizontalScrollElasticity = .allowed
            return scroll
        #else
            let scroll = UIScrollView()
            scroll.showsVerticalScrollIndicator = false
            scroll.showsHorizontalScrollIndicator = false
            scroll.alwaysBounceVertical = false
            return scroll
        #endif
    }

    /// Puts `content` in `scroll`.
    static func hold(_ content: PlatformView, in scroll: PlatformScrollView) {
        #if os(macOS)
            scroll.documentView = content
        #else
            scroll.addSubview(content)
        #endif
    }

    /// Tells `scroll` its content's size (iOS asks for it; the Mac reads its document view's frame).
    static func fit(_ scroll: PlatformScrollView, to size: CGSize) {
        #if os(iOS)
            scroll.contentSize = size
        #endif
    }

    #if os(macOS)
        /// A wheel event over a block: sideways to the block's scroll view; up and down past the whole block to what holds
        /// it (the message's text, then the conversation). Never to a view inside the block: a block's parts (a code
        /// block's `CodeBody`) hand vertical scrolls up too, and two handing them to each other recursed until the stack
        /// ran out.
        static func route(_ event: NSEvent, from view: NSView, to scroll: NSScrollView) {
            if isVertical(event) {
                outside(view)?.scrollWheel(with: event)
            } else {
                scroll.scrollWheel(with: event)
            }
        }

        static func isVertical(_ event: NSEvent) -> Bool {
            abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX)
        }

        /// The responder past the outermost block holding `view`: where a vertical scroll goes.
        static func outside(_ view: NSView) -> NSResponder? {
            var block: NSView = view
            var next = view.superview
            while let current = next {
                if current is EmbeddedBlockView { block = current }
                next = current.superview
            }
            return block.nextResponder
        }

        private final class Sideways: NSScrollView {
            override func scrollWheel(with event: NSEvent) {
                if SidewaysScroll.isVertical(event) {
                    SidewaysScroll.outside(self)?.scrollWheel(with: event)
                } else {
                    super.scrollWheel(with: event)
                }
            }
        }
    #endif
}

/// A block a message embeds in its text as its own view (`CodeBlockView`, `DiagramBlockView`): what a vertical scroll
/// inside it passes (`SidewaysScroll.route`).
@MainActor
protocol EmbeddedBlockView: AnyObject {}

#if os(macOS)
    /// A view inside a message's text with its own pointer (a diagram's drawing, which opens on a click): the text view,
    /// which sets the pointer over everything in it, shows this cursor over the view instead of its I-beam.
    @MainActor
    protocol PointerCursor: NSView {
        var pointerCursor: NSCursor { get }
    }
#endif

/// The header of a block embedded in a message's text (`CodeBlockView`, `DiagramBlockView`), drawn natively: its label
/// (a code block's language, `MERMAID`) as a section label, upper case and tracked, an optional note after it, and its
/// actions as icon buttons at the trailing edge. A copy action shows a check in the success color for the toast's time
/// once it copied, as `PitonCopyButton` does.
@MainActor
final class BlockHeader: PlatformView {
    /// An action at the header's trailing edge.
    struct Action {
        enum Kind {
            /// Copies `text()`, then shows its check; `label` names what it copies ("Copy code").
            case copy(label: String, text: () -> String)
            /// An icon button that runs `run`: its symbol and its label (a tooltip and the accessibility label).
            case run(symbol: String, label: String, run: () -> Void)
        }

        let kind: Kind
    }

    private var look: CodeBlockLook
    private let label = PlatformLabel()
    private var buttons: [PlatformButton] = []
    private var actions: [Action] = []
    /// The copy showing its check, until the toast's time is up.
    private var copied: Task<Void, Never>?
    private var copiedIndex: Int?

    init(look: CodeBlockLook) {
        self.look = look
        super.init(frame: .zero)
        #if os(macOS)
            label.isEditable = false
            label.isBordered = false
            label.drawsBackground = false
            label.lineBreakMode = .byTruncatingTail
        #else
            isOpaque = false
            backgroundColor = .clear
        #endif
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("not from a coder") }

    /// Shows `title` (and `note` after it, dimmer) and `actions`, the last at the trailing edge, in `look`: a new one (the
    /// theme changed) draws them in its colors.
    func show(title: String, note: String?, actions: [Action], look: CodeBlockLook) {
        if look != self.look {
            self.look = look
            setNeedsLayoutCompat()
        }
        let text = NSMutableAttributedString(
            string: title.uppercased(),
            attributes: [.font: look.label, .foregroundColor: look.dim, .kern: look.tracking])
        if let note {
            text.append(
                NSAttributedString(
                    string: " · " + note.uppercased(),
                    attributes: [
                        .font: look.label, .foregroundColor: look.dim.withAlphaComponent(0.7), .kern: look.tracking,
                    ]))
        }
        #if os(macOS)
            label.attributedStringValue = text
        #else
            label.attributedText = text
        #endif
        let rebuilt = actions.count != self.actions.count || buttons.isEmpty
        self.actions = actions
        if rebuilt {
            for button in buttons { button.removeFromSuperview() }
            buttons = actions.indices.map { index in
                let button = makeButton(index)
                addSubview(button)
                return button
            }
            setNeedsLayoutCompat()
        }
        // Every button shows its new action (a toggle's other symbol): a copy still showing its check keeps it.
        for index in actions.indices where !(copiedIndex == index && copied != nil) {
            showSymbol(index, done: false)
        }
    }

    private func makeButton(_ index: Int) -> PlatformButton {
        #if os(macOS)
            let button = NSButton(title: "", target: self, action: #selector(tapped(_:)))
            button.isBordered = false
            button.bezelStyle = .regularSquare
            button.setButtonType(.momentaryChange)
            button.imagePosition = .imageOnly
        #else
            let button = UIButton(type: .system)
            button.addTarget(self, action: #selector(tapped(_:)), for: .touchUpInside)
        #endif
        button.tag = index
        return button
    }

    @objc private func tapped(_ sender: PlatformButton) {
        guard actions.indices.contains(sender.tag) else { return }
        switch actions[sender.tag].kind {
        case .copy(_, let text):
            Pasteboard.copy(text())
            showSymbol(sender.tag, done: true)
            copied?.cancel()
            let index = sender.tag
            copiedIndex = index
            copied = Task { [weak self, look] in
                try? await Task.sleep(for: .seconds(look.toast))
                guard !Task.isCancelled, let self else { return }
                self.copied = nil
                self.showSymbol(index, done: false)
            }
        case .run(_, _, let run):
            run()
        }
    }

    /// A button's symbol: fainter than the dim color, or a copy's check in the success color once it copied.
    private func showSymbol(_ index: Int, done: Bool) {
        guard buttons.indices.contains(index), actions.indices.contains(index) else { return }
        let button = buttons[index]
        let (name, label): (String, String) =
            switch actions[index].kind {
            case .copy(let label, _): done ? ("checkmark", "Copied") : ("square.on.square", label)
            case .run(let symbol, let label, _): (symbol, label)
            }
        let color = done ? look.success : look.dim.withAlphaComponent(0.55)
        #if os(macOS)
            let configuration = NSImage.SymbolConfiguration(pointSize: look.label.pointSize, weight: .regular)
                .applying(.init(paletteColors: [color]))
            button.image = NSImage(systemSymbolName: name, accessibilityDescription: label)?
                .withSymbolConfiguration(configuration)
            button.toolTip = label
        #else
            let configuration = UIImage.SymbolConfiguration(pointSize: look.label.pointSize)
            button.setImage(
                UIImage(systemName: name, withConfiguration: configuration)?.withTintColor(
                    color, renderingMode: .alwaysOriginal), for: .normal)
            button.accessibilityLabel = label
        #endif
    }

    #if os(macOS)
        override var isFlipped: Bool { true }

        override func layout() {
            super.layout()
            place()
        }
    #else
        override func layoutSubviews() {
            super.layoutSubviews()
            place()
        }
    #endif

    /// The label from the leading pad, the buttons from the trailing one, each a glyph's square.
    private func place() {
        guard bounds.width > 0 else { return }
        let glyph = look.label.pointSize + 8
        let line = ceil(look.label.ascender - look.label.descender + look.label.leading)
        var trailing = bounds.width - look.pad + 4
        for button in buttons.reversed() {
            trailing -= glyph
            button.frame = CGRect(x: trailing, y: (bounds.height - glyph) / 2, width: glyph, height: glyph)
            trailing -= 2
        }
        label.frame = CGRect(
            x: look.pad, y: (bounds.height - line) / 2, width: max(trailing - look.pad - 4, 0), height: line)
    }
}
