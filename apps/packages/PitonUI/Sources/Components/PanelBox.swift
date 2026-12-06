import SwiftUI

/// A context panel box: a tile with a small uppercase header (a warning mark when its facts are old, a trailing note,
/// and a mode chevron when the box has an extended form) over rows separated by hairlines. Built from `PitonTile`, so
/// it shares the session cards' look.
struct PitonBox<Content: View>: View {
    let title: String
    var note: String?
    /// Why the box's facts are old (a failed read): a warning mark beside the title, the details in its tooltip (a tap
    /// on touch).
    var problem: String?
    /// The box's mode, when it has two: the header's chevron switches it.
    var extended: Binding<Bool>?
    @ViewBuilder var content: () -> Content
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: theme.space.s) {
                SectionLabel(title)
                if let problem { ProblemMark(details: problem) }
                Spacer(minLength: theme.space.s)
                if let note {
                    Text(note)
                        .font(theme.typography.data(.label))
                        .foregroundStyle(theme.dim)
                        .lineLimit(1)
                }
                if let extended {
                    Button {
                        extended.wrappedValue.toggle()
                    } label: {
                        Label(
                            extended.wrappedValue ? "Show less" : "Show more",
                            systemImage: extended.wrappedValue ? "chevron.up" : "chevron.down")
                    }
                    .buttonStyle(PitonButton(.glyph, role: .quiet))
                    .font(theme.typography.data(.label))
                    .foregroundStyle(theme.dim)
                    .help(extended.wrappedValue ? "Show less" : "Show more")
                    .pointingCursor()
                    .glyphEdge()
                }
            }
            .padding(.leading, theme.space.m)
            .padding(.trailing, theme.space.s)
            .padding(.top, theme.space.xs)
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .padding(.bottom, theme.space.xs)
        }
        .pitonTile()
    }
}

/// A box's warning: a small mark in the warning color whose tooltip (a tap on touch) holds the details.
private struct ProblemMark: View {
    let details: String
    @State private var shown = false
    @Environment(\.theme) private var theme

    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .font(theme.typography.data(.label))
            .foregroundStyle(theme.warning.fg)
            .help(details)
            .contentShape(Rectangle())
            .onTapGesture { shown.toggle() }
            .popover(isPresented: $shown) {
                Text(details)
                    .font(theme.typography.data(.caption))
                    .foregroundStyle(theme.text)
                    .padding(theme.space.m)
                    .frame(maxWidth: 320)
                    .presentationCompactAdaptation(.popover)
            }
            .accessibilityLabel("Out of date: \(details)")
    }
}

/// A row of a box: an optional leading symbol, its label, and trailing content; a hairline above every row but the
/// first in its box (`PitonBoxRows`). A link row opens its page; on the Mac the pointer turns into a hand over it.
struct PitonBoxRow<Trailing: View>: View {
    let label: String
    var detail: String?
    var systemImage: String?
    var link: String?
    var indent = false
    @ViewBuilder var trailing: () -> Trailing
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: theme.space.s + 2) {
            if let systemImage {
                Image(systemName: systemImage)
                    .foregroundStyle(theme.secondary)
                    .frame(width: theme.length("font.body.size"))
            } else if indent {
                Color.clear.frame(width: theme.length("font.body.size"))
            }
            HStack(spacing: theme.space.xs + 2) {
                Text(label)
                    .font(theme.typography.content(.callout))
                    .foregroundStyle(theme.text)
                if let detail {
                    Text(detail)
                        .font(theme.typography.data(.caption))
                        .foregroundStyle(theme.dim)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer(minLength: theme.space.s)
            trailing()
        }
        .padding(.horizontal, theme.space.m)
        .padding(.vertical, theme.space.s)
        .frame(minHeight: theme.length("control.icon.size"))
        .contentShape(Rectangle())
        .onTapGesture {
            if let link { Browser.open(link) }
        }
        .pointingCursor(link != nil)
        .accessibilityAddTraits(link != nil ? .isLink : [])
    }
}

extension PitonBoxRow where Trailing == EmptyView {
    init(_ label: String, detail: String? = nil, systemImage: String? = nil, link: String? = nil, indent: Bool = false)
    {
        self.init(label: label, detail: detail, systemImage: systemImage, link: link, indent: indent) { EmptyView() }
    }
}

extension PitonBoxRow {
    init(
        _ label: String, detail: String? = nil, systemImage: String? = nil, link: String? = nil, indent: Bool = false,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.label = label
        self.detail = detail
        self.systemImage = systemImage
        self.link = link
        self.indent = indent
        self.trailing = trailing
    }
}

/// A hairline between a box's rows.
struct PitonBoxDivider: View {
    @Environment(\.theme) private var theme

    var body: some View {
        Rectangle().fill(theme.hairline).frame(height: theme.borderWidth)
    }
}

/// A box's value in a small rounded chip, in a role's tint: a status, a state.
struct PitonChip: View {
    let text: String
    var role: Role = .quiet

    init(_ text: String, role: Role = .quiet) {
        self.text = text
        self.role = role
    }

    var body: some View {
        PitonBadge(text, role: role)
    }
}

/// A labeled bar: what's used of something, with its value on the right.
struct PitonMeter: View {
    let label: String
    let value: String
    /// 0...1; nil: no bar (nothing known).
    let fraction: Double?
    var zone: MeterZone = .normal
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.xs + 2) {
            HStack {
                Text(label).font(theme.typography.content(.callout)).foregroundStyle(theme.secondary)
                Spacer(minLength: theme.space.s)
                Text(value).font(theme.typography.data(.caption)).foregroundStyle(theme.text).lineLimit(1)
            }
            if let fraction {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule().fill(theme.hairline)
                        Capsule()
                            .fill(zone.color(theme))
                            .frame(width: geometry.size.width * min(max(fraction, 0), 1))
                    }
                }
                .frame(height: theme.space.xs + 1)
            }
        }
        .padding(.horizontal, theme.space.m)
        .padding(.vertical, theme.space.s)
    }
}

/// Where a meter's value stands: normal draws the bar neutral (`meter.normal.color`), so only a warning or danger zone
/// gets a color.
enum MeterZone: Equatable {
    case normal, warning, danger

    func color(_ theme: Theme) -> Color {
        switch self {
        case .normal: theme.color("meter.normal.color")
        case .warning: theme.warning.fg
        case .danger: theme.danger.fg
        }
    }
}

/// A row of equal tags, each a symbol and a short value, with its details on hover (a tap on touch).
struct PitonTags<Tag: Identifiable>: View {
    let tags: [Tag]
    let symbol: (Tag) -> String
    let title: (Tag) -> String
    let details: (Tag) -> String
    var tint: (Tag) -> Color? = { _ in nil }
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: theme.space.s) {
            ForEach(tags) { tag in
                TagView(symbol: symbol(tag), title: title(tag), details: details(tag), tint: tint(tag))
            }
        }
        .padding(.horizontal, theme.space.s + 2)
        .padding(.vertical, theme.space.s)
    }

    private struct TagView: View {
        let symbol: String
        let title: String
        let details: String
        let tint: Color?
        @State private var shown = false
        @Environment(\.theme) private var theme

        var body: some View {
            HStack(spacing: theme.space.xs + 2) {
                Image(systemName: symbol)
                Text(title).lineLimit(1)
            }
            .font(theme.typography.content(.footnote))
            .foregroundStyle(tint ?? theme.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, theme.space.s)
            .pitonShape(.m, fill: theme.base, border: .clear, borderWidth: 0)
            .contentShape(Rectangle())
            .help(details)
            .onTapGesture { shown.toggle() }
            .popover(isPresented: $shown) {
                Text(details)
                    .font(theme.typography.data(.caption))
                    .foregroundStyle(theme.text)
                    .padding(theme.space.m)
                    .presentationCompactAdaptation(.popover)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title): \(details)")
        }
    }
}
