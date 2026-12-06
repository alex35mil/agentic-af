import SwiftUI

/// How a badge writes its text.
enum BadgeLettering {
    /// A label: uppercase, spaced (`host`, `draft`, a status).
    case label
    /// A name kept as written, cut in the middle when it doesn't fit (a branch: case matters).
    case verbatim
}

/// A short label in a role's color on its tint: `host`, `sandbox`, a tracker reference, `draft`, a branch.
struct PitonBadge: View {
    let text: String
    var role: Role = .quiet
    var systemImage: String?
    var lettering: BadgeLettering = .label
    @Environment(\.theme) private var theme

    init(_ text: String, role: Role = .quiet, systemImage: String? = nil, lettering: BadgeLettering = .label) {
        self.text = text
        self.role = role
        self.systemImage = systemImage
        self.lettering = lettering
    }

    var body: some View {
        HStack(spacing: theme.space.xs) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text).lineLimit(1).truncationMode(.middle)
        }
        .font(theme.typography.data(.label))
        .tracking(tracking)
        .textCase(textCase)
        .foregroundStyle(role.colors(theme).fg)
        .padding(.horizontal, theme.space.xs + 2)
        .padding(.vertical, 2)
        .pitonShape(.s, fill: role.tint(theme), border: .clear, borderWidth: 0)
    }

    private var tracking: CGFloat {
        switch lettering {
        case .label: theme.labelTracking / 2
        case .verbatim: 0
        }
    }

    private var textCase: Text.Case? {
        switch lettering {
        case .label: .uppercase
        case .verbatim: nil
        }
    }
}
