import Mermaid
import PitonKit
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// A diagram in the Inspector: fitted to the space at first (never above its natural size), zoomed by a pinch
/// (trackpad or touch) and panned by scrolling or dragging, or its Mermaid source as code. Its page is the Inspector's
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
            ZoomingDiagram(diagram: drawn, inset: theme.space.l)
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

/// A diagram in a scroll view that zooms: it opens fitted to the view (never above 1:1), pinches between that and 4×,
/// and pans while larger than the view.
private struct ZoomingDiagram: View {
    let diagram: MermaidDiagram
    let inset: CGFloat

    var body: some View {
        #if os(macOS)
            ZoomingDiagramMac(diagram: diagram, inset: inset)
        #else
            ZoomingDiagramTouch(diagram: diagram, inset: inset)
        #endif
    }
}

#if os(macOS)
    private struct ZoomingDiagramMac: NSViewRepresentable {
        let diagram: MermaidDiagram
        let inset: CGFloat

        func makeNSView(context: Context) -> NSScrollView {
            let scroll = NSScrollView()
            scroll.drawsBackground = false
            scroll.hasHorizontalScroller = true
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.allowsMagnification = true
            scroll.maxMagnification = 4
            let canvas = PanningCanvas()
            scroll.documentView = canvas
            show(in: scroll)
            return scroll
        }

        func updateNSView(_ scroll: NSScrollView, context: Context) {
            show(in: scroll)
        }

        private func show(in scroll: NSScrollView) {
            guard let canvas = scroll.documentView as? PanningCanvas else { return }
            let size = CGSize(width: diagram.size.width + inset * 2, height: diagram.size.height + inset * 2)
            canvas.inset = inset
            canvas.show(diagram)
            canvas.frame = CGRect(origin: .zero, size: size)
            // Fitted once laid out: the scroll view has its size only after the first layout.
            DispatchQueue.main.async {
                let available = scroll.contentSize
                guard available.width > 0, available.height > 0 else { return }
                let fit = min(1, available.width / size.width, available.height / size.height)
                scroll.minMagnification = min(fit, 1)
                scroll.magnification = fit
            }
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
        let diagram: MermaidDiagram
        let inset: CGFloat

        func makeUIView(context: Context) -> FittingScroll {
            FittingScroll()
        }

        func updateUIView(_ scroll: FittingScroll, context: Context) {
            scroll.show(diagram, inset: inset)
        }

        /// Zooms its canvas between fitted (at most 1:1) and 4×, centered while smaller than the view.
        final class FittingScroll: UIScrollView, UIScrollViewDelegate {
            private let canvas = DiagramCanvas()
            private var fitted = false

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

            func show(_ diagram: MermaidDiagram, inset: CGFloat) {
                canvas.inset = inset
                canvas.show(diagram)
                let size = CGSize(width: diagram.size.width + inset * 2, height: diagram.size.height + inset * 2)
                if canvas.bounds.size != size {
                    zoomScale = 1
                    canvas.frame = CGRect(origin: .zero, size: size)
                    contentSize = size
                    fitted = false
                }
                setNeedsLayout()
            }

            override func layoutSubviews() {
                super.layoutSubviews()
                if !fitted, bounds.width > 0, bounds.height > 0, canvas.bounds.width > 0 {
                    let fit = min(1, bounds.width / canvas.bounds.width, bounds.height / canvas.bounds.height)
                    minimumZoomScale = fit
                    zoomScale = fit
                    fitted = true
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
