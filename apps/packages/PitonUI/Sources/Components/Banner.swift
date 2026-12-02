import SwiftUI

/// A message inline with the content, in a role's color on its tint: a connection being retried, a change the host
/// refused, a list that failed to load. `dismiss` adds a close button.
struct PitonBanner: View {
    let text: String
    var role: Role = .warning
    var systemImage: String?
    var dismiss: (() -> Void)?
    @Environment(\.theme) private var theme

    init(_ text: String, role: Role = .warning, systemImage: String? = nil, dismiss: (() -> Void)? = nil) {
        self.text = text
        self.role = role
        self.systemImage = systemImage
        self.dismiss = dismiss
    }

    var body: some View {
        let color = role.colors(theme).fg
        HStack(alignment: .firstTextBaseline, spacing: theme.space.s) {
            Image(systemName: systemImage ?? Self.symbol(role))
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
        .font(theme.typography.data(.caption))
        .foregroundStyle(color)
        .padding(.horizontal, theme.space.m)
        .padding(.vertical, theme.space.s)
        .pitonShape(.s, fill: role.tint(theme), border: color.opacity(0.35))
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
