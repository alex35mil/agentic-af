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
                .labelStyle(style.kind == .icon ? AnyLabelStyle(.iconOnly) : AnyLabelStyle(.titleAndIcon))
                .lineLimit(1)
                .foregroundStyle(foreground)
                .padding(.horizontal, style.kind == .icon ? 0 : theme.space.s)
                .frame(minWidth: height, minHeight: height, maxHeight: height)
                .background(background, in: PitonShape(.s, in: theme))
                // Hovered: the muted layer twice over.
                .background(hovered, in: PitonShape(.s, in: theme))
                .contentShape(PitonShape(.s, in: theme))
                .opacity(isEnabled ? (configuration.isPressed ? theme.control.pressed : 1) : theme.control.disabled)
                #if os(macOS)
                    .onHover { hovering = $0 }
                #endif
        }

        private var foreground: Color {
            if style.primary { return theme.accent.onFill }
            if let role = style.role { return role.colors(theme).fg }
            return theme.color("prompt.control.text")
        }

        private var background: Color {
            if style.primary { return theme.accent.fill }
            return theme.color("prompt.control.background")
        }

        private var hovered: Color {
            hovering && isEnabled && !style.primary ? theme.color("prompt.control.background") : .clear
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
