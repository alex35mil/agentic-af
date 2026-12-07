import SwiftUI

/// How a control in a prompt box's buttons row looks: every one the same height (`prompt.control.height`), padding,
/// and corners; neutral and muted (`prompt.control.background`, `.text`) unless it's the send button (`primary`) or a
/// role's (Abort's danger, Host's warning). Pickers and buttons both use it, so the row lines up.
struct PromptControl: ButtonStyle {
    enum Kind: Equatable {
        /// Text with an optional symbol: a picker, a button with a label.
        case label
        /// A symbol in a square: +, Send, Abort.
        case icon
        /// A symbol in a square off the box, over the conversation (Scroll to Bottom): on the box's own surface and outline
        /// (`prompt.border.color`), so it reads as the box's and not the conversation's.
        case floatingIcon
    }

    var kind: Kind = .label
    /// The send button: the accent fill, its on-fill symbol.
    var primary = false
    /// A role's color for its text (Abort, Host); nil: neutral.
    var role: Role?

    func makeBody(configuration: Configuration) -> some View {
        Drawn(configuration: configuration, style: self)
    }

    private struct Drawn: View {
        let configuration: Configuration
        let style: PromptControl
        @State private var hovering = false
        @Environment(\.theme) private var theme
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let height = theme.length("prompt.control.height")
            configuration.label
                .font(theme.typography.content(.footnote))
                .labelStyle(iconOnly ? AnyLabelStyle(.iconOnly) : AnyLabelStyle(.titleAndIcon))
                .lineLimit(1)
                .foregroundStyle(foreground)
                .padding(.horizontal, iconOnly ? 0 : theme.space.s)
                .frame(minWidth: height, minHeight: height, maxHeight: height)
                .background(surface)
                .background(background, in: PitonShape(.s, in: theme))
                // Hovered: the muted layer twice over.
                .background(hovered, in: PitonShape(.s, in: theme))
                .contentShape(PitonShape(.s, in: theme))
                // Disabled reads by its colors (`PromptControlColors`), not by fading: a faded fill turns murky.
                .opacity(configuration.isPressed && isEnabled ? theme.control.pressed : 1)
                #if os(macOS)
                    .onHover { hovering = $0 }
                #endif
        }

        private var iconOnly: Bool {
            switch style.kind {
            case .label: false
            case .icon, .floatingIcon: true
            }
        }

        /// Under the control's own muted layer: the box's surface for one that floats off it.
        @ViewBuilder private var surface: some View {
            switch style.kind {
            case .label, .icon: EmptyView()
            case .floatingIcon:
                PitonShape(.s, in: theme).fill(theme.raised)
                // Inside the edge, as every surface's (`pitonShape`): over the conversation, a centered line showed it through.
                PitonShape(.s, in: theme).strokeBorder(
                    theme.color("prompt.border.color"), lineWidth: theme.borderWidth)
            }
        }

        private var colors: PromptControlColors {
            PromptControlColors(theme: theme, primary: style.primary, role: style.role, enabled: isEnabled)
        }

        private var foreground: Color { colors.foreground }
        private var background: Color { colors.background }

        private var hovered: Color {
            hovering && isEnabled && !style.primary ? theme.color("prompt.control.background") : .clear
        }
    }
}

/// A prompt control's colors in each state. Enabled: the accent fill (primary), a role's text, or neutral. Disabled:
/// neutral and muted whatever it is, its text the tertiary color, so it still reads and doesn't look like a faded
/// accent.
struct PromptControlColors {
    let foreground: Color
    let background: Color

    init(theme: Theme, primary: Bool, role: Role?, enabled: Bool) {
        let muted = theme.color("prompt.control.background")
        switch (enabled, primary, role) {
        case (false, _, _):
            foreground = theme.dim
            background = muted
        case (true, true, _):
            foreground = theme.accent.onFill
            background = theme.accent.fill
        case (true, false, let role?):
            foreground = role.colors(theme).fg
            background = muted
        case (true, false, nil):
            foreground = theme.color("prompt.control.text")
            background = muted
        }
    }
}

/// A label style chosen at run time.
struct AnyLabelStyle: LabelStyle {
    private let make: (Configuration) -> AnyView

    init<Style: LabelStyle>(_ style: Style) {
        make = { AnyView(style.makeBody(configuration: $0)) }
    }

    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}
