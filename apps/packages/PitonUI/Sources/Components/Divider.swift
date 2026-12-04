import SwiftUI

/// A hairline across the space it gets: across it (the default), or down it (`.vertical`), as between two panes.
struct PitonDivider: View {
    var axis: Axis = .horizontal
    @Environment(\.theme) private var theme

    var body: some View {
        switch axis {
        case .horizontal: Rectangle().fill(theme.hairline).frame(height: theme.borderWidth)
        case .vertical: Rectangle().fill(theme.hairline).frame(width: theme.borderWidth)
        }
    }
}
