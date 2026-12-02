import SwiftUI

/// A hairline across the space it gets.
struct PitonDivider: View {
    @Environment(\.theme) private var theme

    var body: some View {
        Rectangle().fill(theme.hairline).frame(height: theme.borderWidth)
    }
}
