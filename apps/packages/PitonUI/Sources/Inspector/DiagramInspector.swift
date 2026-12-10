import Mermaid
import PitonKit
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// A diagram in the Inspector: at its natural size, the message's, centered while it fits and panned by dragging or
/// scrolling when it doesn't; a pinch (trackpad or touch) zooms it out to the whole diagram or in to 4×. Or its Mermaid
/// source as code. Its page is the Inspector's
/// (a `MarkdownDiagram.Page` in its subject), so the switch in the bar's middle and the Toggle Inspector View key (⇥) change the
/// same thing; the copy at the bar's end is Copy Inspected's (⌘C).
struct DiagramInspector: View {
    let diagram: MarkdownDiagram
    let page: MarkdownDiagram.Page
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography
    @Environment(ActionHandler.self) private var actions

    var body: some View {
        InspectorFrame {
            PitonSegmented(
                selection: Binding(get: { page }, set: { actions.inspector = actions.inspector?.showing($0) }),
                options: [(.drawing, "Diagram"), (.source, "Source")]
            )
            .frame(width: 200)
            .help(help("Switch view", actions.keymap.menuChord(for: .toggleInspectorView, on: actions.path)))
        } actions: {
            // ⌘C is the Edit menu's, not a binding: the Inspector answers it (`pressInInspector`), and the button shows
            // its check then too.
            PitonCopyButton(
                help("Copy diagram source", KeyChord(.c, [.command])), look: .control,
                copiedElsewhere: actions.copiedInspected
            ) { diagram.source }
        } content: {
            switch page {
            case .drawing: drawing
            case .source: source
            }
        }
    }

    /// A control's tooltip: its title, and the key that does it.
    private func help(_ title: String, _ chord: KeyChord?) -> String {
        chord.map { "\(title) (\(KeyEquivalents.display($0)))" } ?? title
    }

    @ViewBuilder private var drawing: some View {
        switch DiagramLook.cached(theme: theme, typography: typography).diagram(diagram.source) {
        case .drawn(let drawn):
            ZoomingDiagram(shown: ShownDiagram(source: diagram.source, drawn: drawn, inset: theme.space.l))
        case .failed(let failure):
            PitonEmptyState(failure.note.capitalizedFirst, systemImage: "exclamationmark.triangle")
        }
    }

    private var source: some View {
        ScrollView(.vertical) {
            PitonCode(
                diagram.source.split(separator: "\n", omittingEmptySubsequences: false).map {
                    .line(CodeLine(runs: [CodeRun(text: String($0))], number: nil, change: .none))
                }, height: .whole, inset: .roomy)
        }
    }
}

extension String {
    fileprivate var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

/// A diagram in a scroll view: it opens at 1:1 (the message's size), centered while smaller than the view, and pans
/// while larger. A pinch zooms between the whole diagram in view (never above 1:1) and 4×. It's set up when the diagram
/// changes, never on a redraw, so a pinch or a pan stays.
private struct ZoomingDiagram: View {
    let shown: ShownDiagram

    var body: some View {
        #if os(macOS)
            ZoomingDiagramMac(shown: shown)
        #else
            ZoomingDiagramTouch(shown: shown)
        #endif
    }
}

/// What the Inspector's scroll view shows: a drawn diagram, `inset` from its edges. Two have the same layout when their
/// source and their size as drawn are (the size follows the theme's fonts): a redraw, or a new look of the same size
/// (a color change), is drawn again but keeps the zoom and the pan.
struct ShownDiagram {
    let source: String
    let drawn: MermaidDiagram
    let inset: CGFloat

    /// Its canvas's size: the drawing and its inset on every side.
    var size: CGSize {
        CGSize(width: drawn.size.width + inset * 2, height: drawn.size.height + inset * 2)
    }

    func hasSameLayout(as other: ShownDiagram?) -> Bool {
        guard let other else { return false }
        return source == other.source && size == other.size
    }
}

#if os(macOS)
    private struct ZoomingDiagramMac: NSViewRepresentable {
        let shown: ShownDiagram

        func makeNSView(context: Context) -> DiagramScroll {
            DiagramScroll()
        }

        func updateNSView(_ scroll: DiagramScroll, context: Context) {
            scroll.show(shown)
        }
    }

    /// The Inspector's scroll view on the Mac: the diagram at 1:1, centered while it fits (`CenteringClip`), zoomed by a
    /// pinch from the whole diagram in view up to 4×.
    final class DiagramScroll: NSScrollView {
        private let canvas = PanningCanvas()
        private(set) var shown: ShownDiagram?

        override init(frame: NSRect) {
            super.init(frame: frame)
            drawsBackground = false
            hasHorizontalScroller = true
            hasVerticalScroller = true
            autohidesScrollers = true
            allowsMagnification = true
            maxMagnification = 4
            contentView = CenteringClip()
            documentView = canvas
        }

        required init?(coder: NSCoder) { fatalError("not from a coder") }

        /// Draws `next`; a new layout opens at 1:1 from its top-left corner, the same one keeps the zoom and the pan.
        func show(_ next: ShownDiagram) {
            let laidOut = next.hasSameLayout(as: shown)
            shown = next
            canvas.inset = next.inset
            canvas.show(next.drawn)
            guard !laidOut else { return }
            magnification = 1
            canvas.frame = CGRect(origin: .zero, size: next.size)
            scroll(to: .zero)
            setMinMagnification()
        }

        /// After a resize too: the visible area kept within the diagram, or centered on it while it fits.
        override func tile() {
            super.tile()
            setMinMagnification()
            scroll(to: contentView.bounds.origin)
        }

        /// Scrolls to `origin`, as the clip allows it (`CenteringClip`).
        private func scroll(to origin: NSPoint) {
            let clip = contentView
            clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
            reflectScrolledClipView(clip)
        }

        /// The smallest zoom: the whole diagram in view, never above 1:1.
        private func setMinMagnification() {
            let size = canvas.frame.size
            let available = contentSize
            guard size.width > 0, size.height > 0, available.width > 0, available.height > 0 else { return }
            minMagnification = min(1, available.width / size.width, available.height / size.height)
        }
    }

    /// A clip view that centers its document while the document is smaller than it, on each axis.
    final class CenteringClip: NSClipView {
        override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
            var rect = super.constrainBoundsRect(proposed)
            guard let document = documentView else { return rect }
            let frame = document.frame
            if rect.width > frame.width { rect.origin.x = (frame.width - rect.width) / 2 }
            if rect.height > frame.height { rect.origin.y = (frame.height - rect.height) / 2 }
            return rect
        }
    }

    /// The Inspector's diagram, dragged to pan (the mouse down moves the view, as a hand would): an open hand over it,
    /// closed while dragging. Only the Inspector's: the message's diagram leaves a drag to the text's selection.
    final class PanningCanvas: DiagramCanvas {
        /// Where the drag started, in the window, and the visible area's origin then.
        private var drag: (start: NSPoint, origin: NSPoint)?

        override func resetCursorRects() {
            addCursorRect(visibleRect, cursor: drag == nil ? .openHand : .closedHand)
        }

        override func mouseDown(with event: NSEvent) {
            guard let clip = enclosingScrollView?.contentView else { return }
            drag = (event.locationInWindow, clip.bounds.origin)
            NSCursor.closedHand.set()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let drag, let scroll = enclosingScrollView else { return }
            let clip = scroll.contentView
            // The window's movement, in the document's (magnified) points; the document is flipped, so down is +y.
            let moved = NSPoint(
                x: (event.locationInWindow.x - drag.start.x) / scroll.magnification,
                y: (event.locationInWindow.y - drag.start.y) / scroll.magnification)
            let wanted = NSPoint(x: drag.origin.x - moved.x, y: drag.origin.y + moved.y)
            clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: wanted, size: clip.bounds.size)).origin)
            scroll.reflectScrolledClipView(clip)
        }

        override func mouseUp(with event: NSEvent) {
            drag = nil
            NSCursor.openHand.set()
            window?.invalidateCursorRects(for: self)
        }
    }
#else
    private struct ZoomingDiagramTouch: UIViewRepresentable {
        let shown: ShownDiagram

        func makeUIView(context: Context) -> DiagramScroll {
            DiagramScroll()
        }

        func updateUIView(_ scroll: DiagramScroll, context: Context) {
            scroll.show(shown)
        }

        /// Opens its canvas at 1:1 and zooms it between the whole diagram in view (at most 1:1) and 4×, centered while
        /// smaller than the view.
        final class DiagramScroll: UIScrollView, UIScrollViewDelegate {
            private let canvas = DiagramCanvas()
            private var shown: ShownDiagram?

            override init(frame: CGRect) {
                super.init(frame: frame)
                delegate = self
                maximumZoomScale = 4
                showsVerticalScrollIndicator = false
                showsHorizontalScrollIndicator = false
                backgroundColor = .clear
                addSubview(canvas)
            }

            required init?(coder: NSCoder) { fatalError("not from a coder") }

            /// Draws `next`; a new layout opens at 1:1 from its top-left corner, the same one keeps the zoom and the pan.
            func show(_ next: ShownDiagram) {
                let laidOut = next.hasSameLayout(as: shown)
                shown = next
                canvas.inset = next.inset
                canvas.show(next.drawn)
                guard !laidOut else { return }
                zoomScale = 1
                canvas.frame = CGRect(origin: .zero, size: next.size)
                contentSize = next.size
                contentOffset = .zero
                setNeedsLayout()
            }

            override func layoutSubviews() {
                super.layoutSubviews()
                // The smallest zoom: the whole diagram in view, never above 1:1.
                if let size = shown?.size, bounds.width > 0, bounds.height > 0 {
                    minimumZoomScale = min(1, bounds.width / size.width, bounds.height / size.height)
                }
                center()
            }

            func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }

            func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }

            /// Centered while smaller than the view.
            private func center() {
                let x = max((bounds.width - contentSize.width) / 2, 0)
                let y = max((bounds.height - contentSize.height) / 2, 0)
                contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
            }
        }
    }
#endif
