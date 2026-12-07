import SwiftUI

#if os(iOS)
    import UIKit
#endif

extension View {
    /// Lets the conversation's history hide the on-screen keyboard, as Messages does: scrolling it follows the keyboard
    /// down, and a tap on it outside a control ends editing. Controls inside (buttons, thumbnails, links) keep their
    /// own taps, which win over this one; text selection is a long press, which this leaves alone. Only focus goes: the
    /// prompt box keeps its text.
    ///
    /// With a hardware keyboard connected (an iPad's) neither applies, so focus stays where it is and the keys keep
    /// working. The Mac has no on-screen keyboard: nothing changes there.
    func dismissesKeyboard() -> some View {
        modifier(KeyboardDismissal())
    }
}

private struct KeyboardDismissal: ViewModifier {
    #if os(iOS)
        @State private var keyboard = HardwareKeyboard.shared
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
            // One view tree whatever the keyboard: switching trees as a keyboard connects would recreate the scroll view
            // and lose its place.
            content
                .scrollDismissesKeyboard(scrollMode)
                .contentShape(Rectangle())
                .gesture(TapGesture().onEnded { endEditing() }, isEnabled: dismisses)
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

        private var scrollMode: ScrollDismissesKeyboardMode { dismisses ? .interactively : .never }

        /// Ends editing wherever it is: the first responder (the prompt box's field) resigns, as UIKit's own dismissal
        /// does.
        private func endEditing() {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
    #endif
}
