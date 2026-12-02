import SwiftUI

/// A short label in a role's color on its tint: `host`, `sandbox`, a tracker reference, `draft`.
struct PitonBadge: View {
    let text: String
    var role: Role = .quiet
    var systemImage: String?
    @Environment(\.theme) private var theme

    init(_ text: String, role: Role = .quiet, systemImage: String? = nil) {
        self.text = text
        self.role = role
        self.systemImage = systemImage
    }

    var body: some View {
        HStack(spacing: theme.space.xs) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text).lineLimit(1)
        }
        .font(theme.typography.data(.label))
        .tracking(theme.labelTracking / 2)
        .textCase(.uppercase)
        .foregroundStyle(role.colors(theme).fg)
        .padding(.horizontal, theme.space.xs + 2)
        .padding(.vertical, 2)
        .pitonShape(.s, fill: role.tint(theme), border: .clear, borderWidth: 0)
    }
}
