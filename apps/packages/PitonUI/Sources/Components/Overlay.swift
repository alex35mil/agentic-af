import SwiftUI

/// A surface over the window: the theme's scrim behind it, centered across and near the top, the theme's overlay width.
/// A click on the scrim calls `close`. A selector is presented in `SelectorOverlay`, which builds on it. It doesn't join the modal stack itself: its presenter does
/// (`.modalDismissal`), as every modal does, so Esc and ⌘W reach it in order.
struct PitonOverlay<Content: View>: View {
    let close: () -> Void
    @ViewBuilder var content: () -> Content
    @Environment(\.theme) private var theme

    var body: some View {
        ZStack(alignment: .top) {
            theme.scrim
                .ignoresSafeArea()
                .onTapGesture(perform: close)
            content()
                .frame(maxWidth: theme.length("overlay.width"))
                .pitonShape(.m, fill: theme.color("overlay.background"))
                .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
                .padding(.top, theme.length("overlay.offset"))
                .padding(.horizontal, theme.space.l)
        }
    }
}
