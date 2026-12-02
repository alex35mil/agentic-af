import SwiftUI

/// A session's state as a dot in its color, glowing as much as the palette says.
struct PitonStatusDot: View {
    let color: Color
    let label: String
    @Environment(\.theme) private var theme

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 6, height: 6)
            .shadow(color: color.opacity(theme.glow), radius: 3)
            .accessibilityLabel(label)
    }
}
