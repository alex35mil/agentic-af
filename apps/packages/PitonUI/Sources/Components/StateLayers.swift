import SwiftUI

/// What an interactive piece looks like in one state, as layers a theme turns on or off: a background, an outline,
/// a bar at the leading edge, and the primary text's color. A zero width or a transparent color is off, so a theme picks
/// any combination (a fill, an outline, a bar) without code. Tokens: `<component>.<state>.background`,
/// `.border.color`, `.border.width`, `.indicator.color`, `.indicator.width`, `.text.color`; a component reads only the
/// layers it declares.
struct StateLayers {
    var background: Color = .clear
    var border: Color = .clear
    var borderWidth: CGFloat = 0
    var indicator: Color = .clear
    var indicatorWidth: CGFloat = 0
    var text: Color?

    /// The layers a component's state declares, read from the theme. Missing ones stay off.
    static func read(_ prefix: String, from theme: Theme, indicator: Bool = false, text: Bool = false) -> StateLayers {
        StateLayers(
            background: theme.color("\(prefix).background"), border: theme.color("\(prefix).border.color"),
            borderWidth: theme.length("\(prefix).border.width"),
            indicator: indicator ? theme.color("\(prefix).indicator.color") : .clear,
            indicatorWidth: indicator ? theme.length("\(prefix).indicator.width") : 0,
            text: text ? theme.color("\(prefix).text.color") : nil)
    }
}

extension View {
    /// Draws `layers` behind and around this view in the theme's corner style at `radius` (a component's own radius
    /// token, such as `row.radius`).
    func stateLayers(_ layers: StateLayers, radius: CGFloat) -> some View {
        modifier(StateLayersModifier(layers: layers, radius: radius))
    }
}

private struct StateLayersModifier: ViewModifier {
    let layers: StateLayers
    let radius: CGFloat
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let shape = PitonShape(radius: radius, in: theme)
        content
            .background(shape.fill(layers.background))
            .overlay(shape.stroke(layers.border, lineWidth: layers.borderWidth))
            .overlay(alignment: .leading) {
                if layers.indicatorWidth > 0 {
                    Rectangle().fill(layers.indicator).frame(width: layers.indicatorWidth)
                        .padding(.vertical, theme.space.xs)
                }
            }
    }
}
