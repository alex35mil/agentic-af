import SwiftUI

/// Nothing to show: a symbol, a title, and an optional hint, centered in the space it gets.
struct PitonEmptyState: View {
    let title: String
    var systemImage: String
    var hint: String?
    @Environment(\.theme) private var theme

    init(_ title: String, systemImage: String, hint: String? = nil) {
        self.title = title
        self.systemImage = systemImage
        self.hint = hint
    }

    var body: some View {
        VStack(spacing: theme.space.s) {
            Image(systemName: systemImage)
                .font(.system(size: theme.length("font.headline.size") * 1.8, weight: .light))
                .foregroundStyle(theme.dim)
            Text(title)
                .font(theme.typography.content(.headline))
                .foregroundStyle(theme.secondary)
            if let hint {
                Text(hint)
                    .font(theme.typography.content(.footnote))
                    .foregroundStyle(theme.dim)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(theme.space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
