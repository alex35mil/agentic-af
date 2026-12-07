import SwiftUI

#if os(iOS)
    import UIKit
#endif

extension View {
    /// Lets the conversation's history hide the on-screen keyboard: a tap on it hides the keyboard at once (a control
    /// tapped still does its own thing), and a drag that starts in it hides the keyboard once the finger reaches `edge`
    /// (the prompt box's top, in global coordinates) or goes below it, over the keyboard included. Only focus goes: the
    /// prompt box keeps its text.
    ///
    /// UIKit recognizers, not SwiftUI's: SwiftUI's tap over selectable text waits out a possible double tap, and the
    /// system's interactive dismissal starts only where the finger meets the keyboard itself, past a box that isn't an
    /// input accessory. Both run alongside every other gesture and never hold one back.
    ///
    /// With a hardware keyboard connected (an iPad's) neither applies, so focus stays where it is and the keys keep
    /// working. The Mac has no on-screen keyboard: nothing changes there.
    func dismissesKeyboard(below edge: CGFloat) -> some View {
        modifier(KeyboardDismissal(edge: edge))
    }
}

private struct KeyboardDismissal: ViewModifier {
    let edge: CGFloat
    #if os(iOS)
        @State private var keyboard = HardwareKeyboard.shared
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
            // One view tree whatever the keyboard: switching trees as a keyboard connects would recreate the scroll view
            // and lose its place. The system's own dismissal is off, so it doesn't race these.
            content
                .scrollDismissesKeyboard(.never)
                .gesture(HistoryTap(isEnabled: dismisses))
                .gesture(HistoryDrag(edge: edge, isEnabled: dismisses))
        #else
            content
        #endif
    }

    #if os(iOS)
        /// Whether the history hides the on-screen keyboard: only while there is one, with no hardware keyboard.
        private var dismisses: Bool {
            switch keyboard.state {
            case .absent: true
            case .connected: false
            }
        }
    #endif
}

#if os(iOS)
    /// Ends editing wherever it is: the first responder (the prompt box's field) resigns, as UIKit's own dismissal does.
    @MainActor
    private func endEditing() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    /// Recognizes alongside everything and waits for nothing, so the history's own gestures (scrolling, buttons, links,
    /// text selection) run as before.
    private final class Alongside: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }

        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer
        ) -> Bool { false }
    }

    /// A single tap anywhere on the history: editing ends as it's recognized.
    private struct HistoryTap: UIGestureRecognizerRepresentable {
        let isEnabled: Bool

        func makeCoordinator(converter: CoordinateSpaceConverter) -> Alongside { Alongside() }

        func makeUIGestureRecognizer(context: Context) -> UITapGestureRecognizer {
            let tap = UITapGestureRecognizer()
            tap.delegate = context.coordinator
            tap.cancelsTouchesInView = false
            tap.isEnabled = isEnabled
            return tap
        }

        func updateUIGestureRecognizer(_ recognizer: UITapGestureRecognizer, context: Context) {
            recognizer.isEnabled = isEnabled
        }

        func handleUIGestureRecognizerAction(_ recognizer: UITapGestureRecognizer, context: Context) {
            guard recognizer.state == .ended else { return }
            endEditing()
        }
    }

    /// A drag from the history: editing ends once, when the finger first reaches `edge` or below it.
    private struct HistoryDrag: UIGestureRecognizerRepresentable {
        let edge: CGFloat
        let isEnabled: Bool

        func makeCoordinator(converter: CoordinateSpaceConverter) -> Alongside { Alongside() }

        func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
            let pan = UIPanGestureRecognizer()
            pan.delegate = context.coordinator
            pan.cancelsTouchesInView = false
            pan.maximumNumberOfTouches = 1
            pan.isEnabled = isEnabled
            return pan
        }

        func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
            recognizer.isEnabled = isEnabled
        }

        func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
            switch recognizer.state {
            case .began, .changed:
                // Editing ending is the once: with nothing editing, resigning again does nothing.
                guard edge > 0, context.converter.location(in: .global).y >= edge else { return }
                endEditing()
            case .possible, .ended, .cancelled, .failed: break
            @unknown default: break
            }
        }
    }
#endif
