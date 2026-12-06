import SwiftUI

extension View {
    /// Something to click that isn't a button: on the Mac the pointer becomes a hand over it, instead of the view
    /// lightening under it, so a panel of links doesn't light up as the pointer crosses it. Touch has no pointer.
    @ViewBuilder
    func pointingCursor(_ active: Bool = true) -> some View {
        #if os(macOS)
            if active {
                pointerStyle(.link)
            } else {
                self
            }
        #else
            self
        #endif
    }
}
