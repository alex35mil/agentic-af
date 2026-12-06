import SwiftUI

#if os(macOS)
    import AppKit
#endif

extension View {
    /// Something to click that isn't a button: on the Mac the pointer becomes a hand over it, instead of the view
    /// lightening under it, so a panel of links doesn't light up as the pointer crosses it. Touch has no pointer.
    @ViewBuilder
    func pointingCursor(_ active: Bool = true) -> some View {
        #if os(macOS)
            if active {
                overlay(HandCursorArea().allowsHitTesting(false))
            } else {
                self
            }
        #else
            self
        #endif
    }
}

#if os(macOS)
    /// An AppKit cursor rect over the view's frame. SwiftUI's `pointerStyle` lost track inside a `List` (an
    /// `NSTableView` that sets the cursor itself): the hand didn't appear over a card, or stayed after the pointer left
    /// it. A cursor rect is the window's own mechanism; AppKit recomputes it whenever the view moves or resizes, and
    /// scrolling a list moves its rows.
    private struct HandCursorArea: NSViewRepresentable {
        func makeNSView(context: Context) -> CursorView { CursorView() }
        func updateNSView(_ view: CursorView, context: Context) {
            view.window?.invalidateCursorRects(for: view)
        }

        final class CursorView: NSView {
            override func resetCursorRects() {
                addCursorRect(bounds, cursor: .pointingHand)
            }

            /// Clicks pass through to the view below: the rect only shapes the pointer.
            override func hitTest(_ point: NSPoint) -> NSView? { nil }

            override func setFrameSize(_ newSize: NSSize) {
                super.setFrameSize(newSize)
                window?.invalidateCursorRects(for: self)
            }
        }
    }
#endif
