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
                overlay(HandCursorArea())
            } else {
                self
            }
        #else
            self
        #endif
    }
}

#if os(macOS)
    /// A tracking area over the view's frame whose owner sets the pointer on entering and on every move inside, and
    /// gives the arrow back on leaving. Its events go to the owner whatever is hit-tested, so it works under SwiftUI's
    /// hosting view and a `List`'s table, which set the cursor themselves (SwiftUI's `pointerStyle` lost track there; a
    /// cursor rect was overridden and never showed; a cursor update goes to the hit-tested view, which this isn't). The
    /// area follows the view's visible rect, so scrolling and resizing keep it right.
    private struct HandCursorArea: NSViewRepresentable {
        func makeNSView(context: Context) -> CursorView { CursorView() }
        func updateNSView(_ view: CursorView, context: Context) {}

        final class CursorView: NSView {
            override init(frame: NSRect) {
                super.init(frame: frame)
                addTrackingArea(
                    NSTrackingArea(
                        rect: .zero,
                        options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                        owner: self))
            }

            required init?(coder: NSCoder) { fatalError("not from a nib") }

            override func mouseEntered(with event: NSEvent) { NSCursor.pointingHand.set() }
            /// Again on every move: a list under it resets the cursor as the pointer moves.
            override func mouseMoved(with event: NSEvent) { NSCursor.pointingHand.set() }
            override func mouseExited(with event: NSEvent) { NSCursor.arrow.set() }

            /// Clicks pass through to the view below: the area only shapes the pointer.
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }
    }
#endif
