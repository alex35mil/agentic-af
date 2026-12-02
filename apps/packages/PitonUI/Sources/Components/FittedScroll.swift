import SwiftUI

/// A scroll view as tall as its content, between `min` and `max`: a short list doesn't leave empty space, a long one
/// stops growing and scrolls. A plain `ScrollView` takes all the height it's offered, so it measures its content and
/// sizes itself to it. `min` and `max` are heights; `rowHeight(rows:)` turns a row count into one.
struct FittedScroll<Content: View>: View {
    var min: CGFloat
    var max: CGFloat
    @ViewBuilder var content: () -> Content
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            content()
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    contentHeight = $0
                }
        }
        .frame(height: Swift.min(Swift.max(contentHeight, min), max))
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// The height of `rows` one-line list rows in the current theme: the body line plus a row's vertical padding. Two-line
/// rows are taller, so a list of them shows fewer at its maximum; the minimum and maximum are about how a list feels,
/// not exact counts.
struct RowMetrics {
    let theme: Theme

    var row: CGFloat {
        let line = theme.length("font.body.size") * 1.25
        return line + 2 * theme.length("row.padding.vertical")
    }

    func height(rows: Double) -> CGFloat { row * CGFloat(rows) }
}
