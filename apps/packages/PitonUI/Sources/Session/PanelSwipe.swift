#if os(iOS)
    import SwiftUI
    import UIKit

    /// A horizontal swipe that starts anywhere it's attached, as the navigation stack's back swipe does, in one
    /// direction only: it begins once a finger moves mostly sideways that way, so a vertical scroll, or a swipe the
    /// other way (the back swipe), is left to its owner. It doesn't begin over something that scrolls sideways itself
    /// (long tool output, an image strip): that drag is the scroller's. `changed` gets how far the finger has moved
    /// that way; `ended` gets where a flick would carry it.
    struct PanelSwipe: UIGestureRecognizerRepresentable {
        enum Direction {
            /// Right to left: pulls a panel in from the right edge.
            case leftward
            /// Left to right: pushes it back out.
            case rightward
        }

        let direction: Direction
        /// Off: it never begins, and the touches are its neighbours'.
        var isEnabled = true
        let changed: (CGFloat) -> Void
        let ended: (CGFloat) -> Void

        func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator(direction: direction) }

        func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
            let pan = UIPanGestureRecognizer()
            pan.delegate = context.coordinator
            pan.maximumNumberOfTouches = 1
            pan.isEnabled = isEnabled
            return pan
        }

        func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
            recognizer.isEnabled = isEnabled
        }

        func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
            let view = recognizer.view
            let distance = sign * recognizer.translation(in: view).x
            switch recognizer.state {
            case .began, .changed: changed(max(distance, 0))
            case .ended:
                // Where a flick carries it: about a fifth of a second at its speed, as UIKit's own paging does.
                ended(max(distance + sign * recognizer.velocity(in: view).x * 0.2, 0))
            case .cancelled, .failed: ended(0)
            case .possible: break
            @unknown default: break
            }
        }

        private var sign: CGFloat {
            switch direction {
            case .leftward: -1
            case .rightward: 1
            }
        }

        final class Coordinator: NSObject, UIGestureRecognizerDelegate {
            let direction: Direction

            init(direction: Direction) {
                self.direction = direction
            }

            /// Only a swipe that starts mostly sideways, this way, and not over a sideways scroller.
            func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
                guard let pan = recognizer as? UIPanGestureRecognizer, let view = pan.view else { return false }
                let velocity = pan.velocity(in: view)
                guard abs(velocity.x) > abs(velocity.y) * 1.5 else { return false }
                let way: Bool
                switch direction {
                case .leftward: way = velocity.x < 0
                case .rightward: way = velocity.x > 0
                }
                return way && !Self.overSidewaysScroller(pan.location(in: view), in: view)
            }

            /// Alongside a scroll view that scrolls only up and down (the conversation): a vertical drag is its, a sideways
            /// one this. Never alongside anything else: the back swipe running with the push would close the panel and
            /// go back to the list at once, and a sideways scroller moving with the pull would open the panel over it.
            func gestureRecognizer(
                _ recognizer: UIGestureRecognizer,
                shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
            ) -> Bool {
                guard let scroll = other.view as? UIScrollView, other === scroll.panGestureRecognizer else {
                    return false
                }
                return !Self.scrollsSideways(scroll)
            }

            /// Pushing the open panel away comes before the back swipe: the swipe is the panel's while it's open, and the
            /// back swipe only waits for it to fail (a vertical drag, a leftward one).
            func gestureRecognizer(
                _ recognizer: UIGestureRecognizer,
                shouldBeRequiredToFailBy other: UIGestureRecognizer
            ) -> Bool {
                switch direction {
                case .leftward: return false
                case .rightward: return !(other.view is UIScrollView)
                }
            }

            /// Whether the touch at `point` lands in a scroll view, between it and `root`, that can scroll sideways.
            private static func overSidewaysScroller(_ point: CGPoint, in root: UIView) -> Bool {
                var view = root.hitTest(point, with: nil)
                while let current = view, current !== root {
                    if let scroll = current as? UIScrollView, scrollsSideways(scroll) { return true }
                    view = current.superview
                }
                return false
            }

            private static func scrollsSideways(_ scroll: UIScrollView) -> Bool {
                let insets = scroll.adjustedContentInset
                return scroll.contentSize.width + insets.left + insets.right > scroll.bounds.width + 1
            }
        }
    }
#endif
