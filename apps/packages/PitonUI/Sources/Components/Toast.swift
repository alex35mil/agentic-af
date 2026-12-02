import SwiftUI

/// A short message that fades on its own after the theme's toast duration: "Copied", "Saved".
struct PitonToast: View {
    let text: String
    var role: Role = .quiet
    let done: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        Text(text)
            .font(theme.typography.content(.footnote))
            .foregroundStyle(role == .quiet ? theme.text : role.colors(theme).fg)
            .padding(.horizontal, theme.space.m)
            .padding(.vertical, theme.space.s)
            .pitonShape(.m, fill: theme.color("overlay.background"))
            .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
            .task {
                try? await Task.sleep(for: .seconds(theme.number("toast.duration")))
                done()
            }
    }
}
