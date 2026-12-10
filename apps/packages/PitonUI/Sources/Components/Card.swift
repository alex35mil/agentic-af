import SwiftUI

/// A card: content on a surface in the theme's panel shape (raised unless `fill` says), a hairline border unless
/// `border` says, and an optional bar at its leading edge: tool calls, dialogs, the user's messages. Applied as
/// `.pitonCard(...)`.
///
/// The bar sits level with the card's heading: the view its content marks `.cardHeading()` (a message's header, a tool
/// block's), centered on it; without one, level with the first line.
struct PitonCard: ViewModifier {
    var fill: Color?
    var border: Color?
    var marker: Color?
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let height = theme.space.l
        // Read here, on the main actor: the alignment closure isn't.
        let firstLine = theme.space.m + height / 2
        content
            .padding(theme.space.m)
            // The heading's center, or the first line's when the content marks none.
            .alignmentGuide(.cardHeading) { d in d[explicit: .cardHeading] ?? firstLine }
            .frame(maxWidth: .infinity, alignment: .leading)
            .pitonShape(.l, fill: fill ?? theme.raised, border: border)
            .overlay(alignment: Alignment(horizontal: .leading, vertical: .cardHeading)) {
                if let marker {
                    Rectangle().fill(marker).frame(width: theme.markerWidth, height: height)
                        .alignmentGuide(.cardHeading) { $0[VerticalAlignment.center] }
                }
            }
    }
}

extension VerticalAlignment {
    /// A card's heading's center: where its marker sits.
    private enum CardHeading: AlignmentID {
        static func defaultValue(in d: ViewDimensions) -> CGFloat { d[.top] }
    }

    static let cardHeading = VerticalAlignment(CardHeading.self)
}

extension View {
    /// This view is its card's heading: the card's marker centers on it.
    func cardHeading() -> some View {
        alignmentGuide(.cardHeading) { $0[VerticalAlignment.center] }
    }
}

extension View {
    /// This content as a card (`PitonCard`).
    func pitonCard(border: Color? = nil, fill: Color? = nil, marker: Color? = nil) -> some View {
        modifier(PitonCard(fill: fill, border: border, marker: marker))
    }
}
