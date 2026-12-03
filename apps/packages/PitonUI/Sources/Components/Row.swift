import PitonKit
import SwiftUI

/// What a row shows on its trailing side.
enum RowAccessory: Hashable {
    case text(String)
    case badge(String, Role)
    case symbol(String)
}

/// A list row: a leading symbol, a primary line with an optional secondary line under it, and trailing accessories.
/// Selected and hovered states are the theme's state layers (`row.selected.*`, `row.hover.*`), drawn as a highlight
/// inset from the list's edges (`row.inset`) in the theme's control shape; `highlight` and `subtitleHighlight` mark the
/// characters a search matched in each line.
struct PitonRow<Trailing: View>: View {
    let title: String
    var subtitle: String?
    var systemImage: String?
    var accessories: [RowAccessory]
    var selected: Bool
    var highlight: [String.Index]
    var subtitleHighlight: [String.Index]
    @ViewBuilder var trailing: () -> Trailing
    /// Where it sits in a tree (`tree(_:toggle:)`); nil for a flat list.
    private var tree: SelectorTreePlace?
    private var toggle: (() -> Void)?
    /// The pointer over the row, as hovering shows it (`RowHover`).
    @State private var hover = RowHover.outside
    @Environment(\.theme) private var theme

    init(
        _ title: String, subtitle: String? = nil, systemImage: String? = nil, accessories: [RowAccessory] = [],
        selected: Bool = false, highlight: [String.Index] = [], subtitleHighlight: [String.Index] = [],
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.accessories = accessories
        self.selected = selected
        self.highlight = highlight
        self.subtitleHighlight = subtitleHighlight
        self.trailing = trailing
    }

    var body: some View {
        let layers = layers
        HStack(spacing: theme.space.m) {
            if let tree {
                // Indented by depth; a branch's chevron (a click toggles it), a leaf's room for one.
                HStack(spacing: 0) {
                    Color.clear.frame(width: CGFloat(tree.depth) * theme.length("font.body.size"))
                    Group {
                        switch tree.kind {
                        case .branch(let open):
                            Image(systemName: "chevron.right")
                                .rotationEffect(.degrees(open ? 90 : 0))
                                .foregroundStyle(theme.dim)
                                .contentShape(Rectangle())
                                .onTapGesture { toggle?() }
                        case .leaf:
                            Color.clear
                        }
                    }
                    .font(.system(size: theme.length("font.caption.size"), weight: .semibold))
                    .frame(width: theme.length("font.body.size"))
                }
                .padding(.trailing, -theme.space.s)
            }
            if let systemImage {
                Image(systemName: systemImage)
                    .foregroundStyle(selected ? theme.accent.fg : theme.secondary)
                    .frame(width: theme.length("font.body.size") * 1.25)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(marked(title, highlight))
                    .font(theme.typography.content())
                    .foregroundStyle(layers.text ?? theme.text)
                    .lineLimit(1)
                if let subtitle {
                    Text(marked(subtitle, subtitleHighlight))
                        .font(theme.typography.data(.caption))
                        .foregroundStyle(theme.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: theme.space.s)
            ForEach(accessories, id: \.self) { accessory($0) }
            trailing()
        }
        .padding(.horizontal, theme.length("row.padding.horizontal"))
        .padding(.vertical, theme.length("row.padding.vertical"))
        .frame(maxWidth: .infinity, alignment: .leading)
        .stateLayers(layers, radius: theme.length("row.radius"))
        .padding(.horizontal, theme.length("row.inset"))
        .contentShape(Rectangle())
        #if os(macOS)
            // In the window's space: a row that moves under a still pointer sees the same location, so it doesn't
            // count as hovered.
            .onContinuousHover(coordinateSpace: .global) { phase in
                switch phase {
                case .active(let location): hover = hover.pointer(at: location)
                case .ended: hover = .outside
                }
            }
        #endif
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var layers: StateLayers {
        if selected { return .read("row.selected", from: theme, indicator: true, text: true) }
        switch hover {
        case .moving: return .read("row.hover", from: theme)
        case .outside, .resting: return StateLayers()
        }
    }

    /// `string` with the characters at `indices` in the accent.
    private func marked(_ string: String, _ indices: [String.Index]) -> AttributedString {
        var text = AttributedString(string)
        for index in indices {
            guard let start = AttributedString.Index(index, within: text) else { continue }
            let range = start..<text.index(afterCharacter: start)
            text[range].foregroundColor = theme.accent.fg
        }
        return text
    }

    @ViewBuilder private func accessory(_ accessory: RowAccessory) -> some View {
        switch accessory {
        case .text(let text):
            Text(text).font(theme.typography.data(.caption)).foregroundStyle(theme.dim).lineLimit(1)
        case .badge(let text, let role):
            PitonBadge(text, role: role)
        case .symbol(let name):
            Image(systemName: name).foregroundStyle(theme.dim)
        }
    }
}

/// The pointer over a row: hovering shows only while the pointer moves over it. A pointer that rests where rows appear
/// or shift (results arriving, a folder opening) hovers nothing until it moves.
enum RowHover: Equatable {
    case outside
    /// Over the row, but it hasn't moved since it got there: where it entered, for the first move.
    case resting(at: CGPoint)
    /// Over the row, and it moved there.
    case moving

    /// The pointer seen at `location` over the row.
    func pointer(at location: CGPoint) -> RowHover {
        switch self {
        case .outside: .resting(at: location)
        case .resting(let entered): location == entered ? self : .moving
        case .moving: .moving
        }
    }
}

extension PitonRow {
    /// The row in a tree: indented to `place.depth`, with a disclosure chevron for a branch (a click runs `toggle`).
    func tree(_ place: SelectorTreePlace?, toggle: (() -> Void)? = nil) -> PitonRow {
        var row = self
        row.tree = place
        row.toggle = toggle
        return row
    }
}

extension PitonRow where Trailing == EmptyView {
    init(
        _ title: String, subtitle: String? = nil, systemImage: String? = nil, accessories: [RowAccessory] = [],
        selected: Bool = false, highlight: [String.Index] = []
    ) {
        self.init(
            title, subtitle: subtitle, systemImage: systemImage, accessories: accessories, selected: selected,
            highlight: highlight
        ) { EmptyView() }
    }
}
