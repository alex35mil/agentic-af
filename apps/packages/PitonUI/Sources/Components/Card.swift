import SwiftUI

/// A card: content on a surface in the theme's panel shape (raised unless `fill` says), a hairline border unless
/// `border` says, and an optional bar at its leading edge: tool calls, dialogs, the user's messages. Applied as
/// `.pitonCard(...)`.
struct PitonCard: ViewModifier {
    var fill: Color?
    var border: Color?
    var marker: Color?
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content
            .padding(theme.space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .pitonShape(.l, fill: fill ?? theme.raised, border: border)
            .overlay(alignment: .leading) {
                if let marker {
                    Rectangle().fill(marker).frame(width: theme.markerWidth, height: theme.space.l)
                }
            }
    }
}

extension View {
    /// This content as a card (`PitonCard`).
    func pitonCard(border: Color? = nil, fill: Color? = nil, marker: Color? = nil) -> some View {
        modifier(PitonCard(fill: fill, border: border, marker: marker))
    }
}
