import SwiftUI

/// How a tile stands out from the ones around it.
enum TileEmphasis: Equatable {
    case plain
    /// A container holding other tiles (a parent's card in the session list): a deeper fill.
    case nested
    /// The selected one: a stronger fill, square leading corners, and the accent bar down its whole leading edge.
    case selected
}

/// A tile: content on a solid surface in the theme's panel shape, without an outline: the session list's cards and the
/// context panel's boxes. The selected one gets a stronger fill, square leading corners in every corner style, and a
/// straight bar the tile's full height at its leading edge, its only accent. Nothing lightens under the pointer: a
/// clickable tile turns the Mac's pointer into a hand instead (`clickable`). Tokens: `tile.background`,
/// `tile.nested.background`, `tile.selected.background`, `tile.selected.indicator.color`, `.width`. Applied as
/// `.pitonTile(...)`. The conversation's cards, whose outlines carry a role, stay `PitonCard`.
struct PitonTile: ViewModifier {
    var emphasis: TileEmphasis
    var clickable: Bool
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let shape = shape
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(background))
            .overlay(alignment: .leading) {
                switch emphasis {
                case .selected:
                    Rectangle()
                        .fill(theme.color("tile.selected.indicator.color"))
                        .frame(width: theme.length("tile.selected.indicator.width"))
                case .plain, .nested:
                    EmptyView()
                }
            }
            .contentShape(shape)
            .pointingCursor(clickable)
    }

    private var shape: PitonShape {
        let shape = PitonShape(.l, in: theme)
        return switch emphasis {
        case .selected: shape.squaredLeading()
        case .plain, .nested: shape
        }
    }

    private var background: Color {
        switch emphasis {
        case .selected: theme.color("tile.selected.background")
        case .nested: theme.color("tile.nested.background")
        case .plain: theme.color("tile.background")
        }
    }
}

extension View {
    /// This content as a tile (`PitonTile`); `clickable` turns the Mac's pointer into a hand over it.
    func pitonTile(_ emphasis: TileEmphasis = .plain, clickable: Bool = false) -> some View {
        modifier(PitonTile(emphasis: emphasis, clickable: clickable))
    }
}
