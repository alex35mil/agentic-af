import SwiftUI

/// How a button is drawn.
enum ButtonKind: Equatable {
    /// The role's fill, its on-fill text: the one primary action in a place.
    case filled
    /// The role's color as text and outline on a raised surface.
    case outline
    /// The role's color as text only: secondary actions in a toolbar or a footer.
    case ghost
    /// A square with a symbol, outlined: the composer's send and abort.
    case icon
    /// A bare symbol in the role's color (a header's menu): its hit area is an icon button's square with the symbol
    /// centered, the same room on all four sides. At a row's trailing end, `glyphEdge()` lets that room reach past the
    /// row's edge, so the symbol lines up with what's under it.
    case glyph
}

enum ButtonSize: Equatable {
    case s, m
}

/// Piton's button: a kind, a role, and a size, all drawn from the theme. Use it as a button style:
/// `.buttonStyle(PitonButton(.filled))`, `.buttonStyle(PitonButton(.outline, role: .danger))`.
struct PitonButton: ButtonStyle {
    var kind: ButtonKind
    var role: Role
    var size: ButtonSize

    init(_ kind: ButtonKind = .outline, role: Role = .accent, size: ButtonSize = .m) {
        self.kind = kind
        self.role = role
        self.size = size
    }

    func makeBody(configuration: Configuration) -> some View {
        Drawn(configuration: configuration, kind: kind, role: role, size: size)
    }

    private struct Drawn: View {
        let configuration: Configuration
        let kind: ButtonKind
        let role: Role
        let size: ButtonSize
        @Environment(\.theme) private var theme
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let colors = role.colors(theme)
            let control = theme.control
            switch kind {
            case .glyph:
                // The whole frame, not the symbol's shape: the room around it is what makes it easy to hit.
                glyph(colors: colors, control: control)
                    .opacity(isEnabled ? (configuration.isPressed ? control.pressed : 1) : control.disabled)
            case .filled, .outline, .ghost, .icon:
                styled(colors: colors, control: control)
                    .opacity(isEnabled ? (configuration.isPressed ? control.pressed : 1) : control.disabled)
                    .contentShape(PitonShape(.s, in: theme))
            }
        }

        private func glyph(colors: RoleColors, control: Control) -> some View {
            configuration.label
                .labelStyle(.iconOnly)
                .foregroundStyle(colors.fg)
                .frame(width: control.iconSize, height: control.iconSize)
                .contentShape(Rectangle())
        }

        @ViewBuilder
        private func styled(colors: RoleColors, control: Control) -> some View {
            switch kind {
            case .icon:
                configuration.label
                    .labelStyle(.iconOnly)
                    .font(.system(size: control.iconGlyph * scale, weight: control.iconWeight))
                    .foregroundStyle(colors.fg)
                    .frame(width: control.iconSize * scale, height: control.iconSize * scale)
                    .pitonShape(.s, fill: theme.raised, border: colors.fg.opacity(0.6))
            case .glyph:
                glyph(colors: colors, control: control)
            case .filled, .outline, .ghost:
                configuration.label
                    .font(theme.typography.data(size == .s ? .label : .caption))
                    .tracking(control.tracking)
                    .textCase(.uppercase)
                    .lineLimit(1)
                    .foregroundStyle(kind == .filled ? colors.onFill : colors.fg)
                    .padding(.horizontal, paddingH)
                    .padding(.vertical, paddingV)
                    .pitonShape(
                        .s, fill: fill(colors), border: border(colors),
                        borderWidth: kind == .outline ? nil : 0)
            }
        }

        private var scale: CGFloat { size == .s ? 0.75 : 1 }

        private var paddingH: CGFloat {
            size == .s ? theme.length("control.small.padding.horizontal") : theme.control.paddingH
        }

        private var paddingV: CGFloat {
            size == .s ? theme.length("control.small.padding.vertical") : theme.control.paddingV
        }

        private func fill(_ colors: RoleColors) -> Color {
            switch kind {
            case .filled: colors.fill
            case .outline: theme.raised
            case .ghost, .icon, .glyph: .clear
            }
        }

        private func border(_ colors: RoleColors) -> Color {
            switch kind {
            case .outline: colors.fg.opacity(0.7)
            case .filled, .ghost, .icon, .glyph: .clear
            }
        }
    }
}

extension View {
    /// A `.glyph` button at a row's or a card's edge: its hit room past the symbol reaches beyond `edges` (into a card's
    /// padding, or past a row's end), so the symbol, not its hit area, lines up with what's around it, and the room adds
    /// no space. The room stays the same on every side.
    ///
    /// `glyph` is the symbol's size when it isn't the theme's icon glyph (`control.icon.glyph`): the room is what's left
    /// of the square around it.
    func glyphEdge(_ edges: Edge.Set = .trailing, glyph: CGFloat? = nil) -> some View {
        modifier(GlyphEdge(edges: edges, glyph: glyph))
    }
}

private struct GlyphEdge: ViewModifier {
    let edges: Edge.Set
    let glyph: CGFloat?
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content.padding(edges, -(theme.control.iconSize - (glyph ?? theme.control.iconGlyph)) / 2)
    }
}
