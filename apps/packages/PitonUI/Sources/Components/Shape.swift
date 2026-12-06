import SwiftUI

/// How a theme draws corners (`shape.corner`): all four rounded (the built-in style), or two cut at 45°. Each style
/// has its own sizes (`corner.<style>.<size>`).
enum CornerStyle: Equatable {
    case chamfer
    case round

    /// The token's value; an unknown name (a daemon newer than this app) is the built-in style.
    init(token: String?) {
        switch token {
        case "chamfer": self = .chamfer
        case "round", nil: self = .round
        default: self = .round
        }
    }

    /// The token's name for this style: `chamfer`, `round`.
    var token: String {
        switch self {
        case .chamfer: "chamfer"
        case .round: "round"
        }
    }
}

/// A corner size from the theme: a control's (`s`), an overlay's (`m`), a panel's (`l`).
enum CornerSize: CaseIterable {
    case s, m, l

    /// The size's token in the style in effect: `corner.m`.
    var token: String { "corner.\(name)" }

    /// The size's token in `style`: `corner.chamfer.m`.
    func token(in style: CornerStyle) -> String { "corner.\(style.token).\(name)" }

    private var name: String {
        switch self {
        case .s: "s"
        case .m: "m"
        case .l: "l"
        }
    }
}

/// The shape every surface, control, and overlay draws: the theme's corner style at one of its sizes. Views never
/// pick a shape themselves; they ask for a size.
struct PitonShape: InsettableShape {
    let style: CornerStyle
    let size: CGFloat
    /// How far in from the rect it's drawn: `strokeBorder` insets by half the line, so the line sits inside the edge.
    var inset: CGFloat = 0
    /// Its leading corners square, whatever the style: an edge something sits flush against (a selected tile's bar).
    var squareLeading = false

    init(_ size: CornerSize, in theme: Theme) {
        style = theme.cornerStyle
        self.size = theme.corner(size)
    }

    /// The theme's style at a size a component's own token gives (`row.radius`).
    init(radius: CGFloat, in theme: Theme) {
        style = theme.cornerStyle
        size = radius
    }

    func inset(by amount: CGFloat) -> PitonShape {
        var shape = self
        shape.inset += amount
        return shape
    }

    /// The same shape with its leading corners square.
    func squaredLeading() -> PitonShape {
        var shape = self
        shape.squareLeading = true
        return shape
    }

    func path(in rect: CGRect) -> Path {
        let rect = rect.insetBy(dx: inset, dy: inset)
        let size = max(self.size - inset, 0)
        let leading = squareLeading ? 0 : size
        return switch style {
        case .chamfer: Self.chamfer(in: rect, cut: size, leadingCut: leading)
        case .round:
            UnevenRoundedRectangle(
                topLeadingRadius: leading, bottomLeadingRadius: leading, bottomTrailingRadius: size,
                topTrailingRadius: size, style: .continuous
            ).path(in: rect)
        }
    }

    /// The top-trailing corner cut at 45° by `cut`, and the bottom-leading one by `leadingCut`.
    private static func chamfer(in rect: CGRect, cut: CGFloat, leadingCut: CGFloat) -> Path {
        let c = min(cut, rect.width / 2, rect.height / 2)
        let l = min(leadingCut, rect.width / 2, rect.height / 2)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - c, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + c))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + l, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - l))
        path.closeSubpath()
        return path
    }
}

extension View {
    /// Fills and outlines this view's background in the theme's shape: the common surface treatment. The outline is
    /// part of the background, under the content: something drawn over the surface (a menu over a selector) covers it.
    func pitonShape(
        _ size: CornerSize, fill: Color, border: Color? = nil, borderWidth: CGFloat? = nil
    ) -> some View {
        modifier(ShapeBackground(size: size, fill: fill, border: border, borderWidth: borderWidth))
    }
}

private struct ShapeBackground: ViewModifier {
    let size: CornerSize
    let fill: Color
    let border: Color?
    let borderWidth: CGFloat?
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let shape = PitonShape(size, in: theme)
        content
            .background {
                shape.fill(fill)
                // Inside the edge, over the fill: a stroke centered on the edge put its outer half outside the fill,
                // and the border colors are translucent, so what's behind showed through it (a card's outline under
                // the prompt box; checked by rendering both).
                shape.strokeBorder(border ?? theme.hairline, lineWidth: borderWidth ?? theme.borderWidth)
            }
            .contentShape(shape)
    }
}
