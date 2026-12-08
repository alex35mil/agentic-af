import SwiftUI

/// A message inline with the content, by a role, in one of two styles (`Style`): a connection being retried, a change
/// the host refused, a list that failed to load (`.inline`); a notice or an error in the conversation (`.row`).
/// `dismiss` adds a close button.
struct PitonBanner: View {
    enum Style {
        /// Caption text in the role's color on its tint: a status line in a pane.
        case inline
        /// A contained row: the role's icon in its color, the message in readable text, the role's tint, and a marker
        /// the row's full height. What the conversation's history shows.
        case row
    }

    let text: String
    var role: Role = .warning
    var style: Style = .inline
    var systemImage: String?
    var dismiss: (() -> Void)?
    @Environment(\.theme) private var theme

    init(
        _ text: String, role: Role = .warning, style: Style = .inline, systemImage: String? = nil,
        dismiss: (() -> Void)? = nil
    ) {
        self.text = text
        self.role = role
        self.style = style
        self.systemImage = systemImage
        self.dismiss = dismiss
    }

    var body: some View {
        let color = role.colors(theme).fg
        switch style {
        case .inline:
            content(color: color)
                .font(theme.typography.data(.caption))
                .foregroundStyle(color)
                .padding(.horizontal, theme.space.m)
                .padding(.vertical, theme.space.s)
                .pitonShape(.s, fill: role.tint(theme), border: color.opacity(0.35))
        case .row:
            content(color: color)
                .font(theme.typography.content(.callout))
                .foregroundStyle(theme.text)
                .padding(.horizontal, theme.space.m)
                .padding(.vertical, theme.space.s)
                .frame(maxWidth: .infinity, alignment: .leading)
                .pitonShape(.s, fill: role.tint(theme), border: color.opacity(0.25))
                .overlay(alignment: .leading) {
                    Rectangle().fill(color).frame(width: theme.markerWidth)
                }
                .clipShape(PitonShape(.s, in: theme))
        }
    }

    private func content(color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.space.s) {
            Image(systemName: systemImage ?? Self.symbol(role))
                .foregroundStyle(color)
            Text(text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if let dismiss {
                Button("Dismiss", systemImage: "xmark", action: dismiss)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
            }
        }
    }

    private static func symbol(_ role: Role) -> String {
        switch role {
        case .danger: "exclamationmark.octagon"
        case .warning: "exclamationmark.triangle"
        case .success: "checkmark.circle"
        case .accent, .info, .quiet: "info.circle"
        }
    }
}
