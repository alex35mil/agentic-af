import PitonKit
import SwiftUI

/// One entry of a Piton menu: a title, an optional symbol and keycap, and what it does. `role: .danger` colors it.
struct MenuEntry: Identifiable {
    let id: String
    let title: String
    /// A second line under the title (a model's `provider/id`); searched with it.
    var subtitle: String?
    var systemImage: String?
    var shortcut: KeySequence?
    var role: Role = .quiet
    var section: String?
    /// The current value of a select's menu: a check at the trailing edge, and the menu opens on it.
    var chosen = false
    let run: () -> Void

    /// What a search matches: the title, and the subtitle after it.
    var searched: String { subtitle.map { "\(title) \($0)" } ?? title }
}

/// A small searchable list over the content: the theme's menu surface (a step above the overlay it opens over, opaque),
/// a search field (`search`), rows with keycaps.
/// ↑↓ move, ↩ runs, typing searches. A select's options and the picker's ⌘K and ⇧⌘K menus are these. Closing
/// (Esc, a click outside) is its presenter's.
struct PitonMenuList: View {
    let entries: [MenuEntry]
    var title: String?
    var search: MenuSearch = .whenLong
    /// The most height the whole menu may take (its presenter's room); nil: only the theme's row count bounds it. Past
    /// it, the list scrolls, so the menu never runs out of its presenter (under the window's toolbar).
    var room: CGFloat?
    /// How wide it is: the standard width, or its widest entry's within bounds.
    var width: MenuWidth = .standard
    let close: () -> Void
    /// The widest entry's natural width, measured, for `.fitting`.
    @State private var widest: CGFloat = 0
    @State private var query = ""
    @State private var selected = 0
    /// The title's and the search field's heights, measured: what the list leaves room for.
    @State private var titleHeight: CGFloat = 0
    @State private var fieldHeight: CGFloat = 0
    /// Where the keys go: the search field when there is one, else the list.
    @FocusState private var focus: MenuFocus?
    @Environment(\.theme) private var theme

    /// When a menu has a search field.
    enum MenuSearch {
        /// Always: a picker's menus, searched as they're typed, like the picker.
        case always
        /// Above six entries: a select's options.
        case whenLong
    }

    private enum MenuFocus: Hashable {
        case list, field
    }

    /// A menu's width.
    enum MenuWidth {
        /// A short list of choices: about 300 pt, never under 240.
        case standard
        /// As wide as its widest entry (title and keycaps in full), from `min` to `max`.
        case fitting(min: CGFloat, max: CGFloat)
    }

    private var searchable: Bool {
        switch search {
        case .always: true
        case .whenLong: entries.count > 6
        }
    }

    var body: some View {
        sized(
            VStack(alignment: .leading, spacing: 0) {
                if let title {
                    Text(title)
                        .font(theme.typography.content(.footnote))
                        .foregroundStyle(theme.dim)
                        .padding(.horizontal, theme.space.m)
                        .padding(.top, theme.space.s)
                        .padding(.bottom, theme.space.xs)
                        .onGeometryChange(for: CGFloat.self) {
                            $0.size.height
                        } action: {
                            titleHeight = $0
                        }
                }
                ScrollViewReader { proxy in
                    FittedScroll(min: 0, max: listMax) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(shown.enumerated()), id: \.element.id) { index, entry in
                                // A new group: a rule after the one before it, as far from the rows as their highlight is
                                // from the menu's sides (`row.inset`), then its title.
                                if index > 0, shown[index - 1].section != entry.section {
                                    PitonDivider().padding(.vertical, theme.length("row.inset"))
                                }
                                if let section = entry.section, index == 0 || shown[index - 1].section != section {
                                    SectionLabel(section)
                                        .padding(.horizontal, theme.space.m)
                                        .padding(.bottom, theme.length("row.inset"))
                                }
                                Button {
                                    run(entry)
                                } label: {
                                    row(entry, selected: index == selected)
                                }
                                .buttonStyle(.plain)
                                // Its own id, apart from the ForEach's: that one also covers the group's rule and title
                                // above the row, so scrolling to it stopped once they showed.
                                .id(Self.rowID(entry.id))
                            }
                            if shown.isEmpty {
                                Text("No matches")
                                    .font(theme.typography.content(.footnote))
                                    .foregroundStyle(theme.dim)
                                    .padding(theme.space.m)
                            }
                        }
                        .padding(.vertical, theme.length("row.inset"))
                    }
                    // The selected entry stays in view as ↑↓ move past the visible ones.
                    .onChange(of: selected) { _, index in
                        guard shown.indices.contains(index) else { return }
                        proxy.scrollTo(Self.rowID(shown[index].id))
                    }
                }
                if searchable {
                    PitonDivider()
                    PitonSearchField(placeholder: "Search…", text: $query, focus: $focus, equals: .field)
                        .onSubmit {
                            if shown.indices.contains(selected) { run(shown[selected]) }
                        }
                        .padding(.horizontal, theme.space.m)
                        .padding(.vertical, theme.space.s)
                        .onGeometryChange(for: CGFloat.self) {
                            $0.size.height
                        } action: {
                            fieldHeight = $0
                        }
                }
            }
        )
        .pitonShape(.m, fill: theme.color("menu.background"))
        .compositingGroup()
        .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
        // Without a field the list itself takes the keys. With one, the list stays out of focus: `.focusable(false)`
        // here would also keep the field inside from taking it.
        .modifier(ListFocus(enabled: !searchable && takesKeys, focus: $focus))
        .task {
            // Touch-only with no search field, nothing types into the menu: taking focus would only drop the keyboard of
            // the field behind it (the prompt box jumping down and back up).
            guard takesKeys else { return }
            // The field joins the window a moment after the menu appears, and setting the same value again is no
            // change: ask after it's in, and once more from no focus in case the first ask came too early.
            let target: MenuFocus = searchable ? .field : .list
            await Task.yield()
            focus = target
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            focus = nil
            await Task.yield()
            focus = target
        }
        .onChange(of: query) { selected = 0 }
        // A select's menu opens on its current value.
        .onAppear { selected = entries.firstIndex(where: \.chosen) ?? 0 }
        .onKeyPress(.downArrow) { move(1) }
        .onKeyPress(.upArrow) { move(-1) }
        // Esc closes the menu only, wherever its focus is (on iOS the focused list or field sees it first).
        .onKeyPress(.escape) {
            close()
            return .handled
        }
        .onKeyPress(.return) {
            guard shown.indices.contains(selected) else { return .handled }
            run(shown[selected])
            return .handled
        }
    }

    private static func rowID(_ id: String) -> String { "row:" + id }

    /// Whether the menu takes keyboard focus: on the Mac, and on iOS with a hardware keyboard (its arrows and ↩ work the
    /// menu), or with a search field (it's typed into). Touch-only, a short menu leaves the on-screen keyboard where it
    /// is.
    private var takesKeys: Bool {
        #if os(macOS)
            true
        #else
            switch HardwareKeyboard.shared.state {
            case .connected: true
            case .absent: searchable
            }
        #endif
    }

    /// One entry as a row: its title, symbol, keycap, and check, in its role's color.
    private func row(_ entry: MenuEntry, selected: Bool) -> some View {
        PitonRow(entry.title, subtitle: entry.subtitle, systemImage: entry.systemImage, selected: selected) {
            if let shortcut = entry.shortcut { PitonKeycap(shortcut) }
            if entry.chosen {
                Image(systemName: "checkmark")
                    .font(.system(size: theme.typography.points(.caption), weight: .semibold))
                    .foregroundStyle(theme.accent.fg)
            }
        }
        .foregroundStyle(entry.role == .quiet ? theme.text : entry.role.colors(theme).fg)
    }

    /// The menu at its width: the standard one, or (`.fitting`) its widest row's natural width within the bounds,
    /// measured from every entry's row laid out unconstrained (hidden), so a search that narrows the list keeps it.
    @ViewBuilder private func sized(_ content: some View) -> some View {
        switch width {
        case .standard:
            content.frame(minWidth: 240, idealWidth: 300)
        case .fitting(let min, let max):
            content
                .frame(width: Swift.min(Swift.max(widest, min), max))
                .background(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(entries) { entry in row(entry, selected: false).fixedSize() }
                    }
                    .fixedSize()
                    .hidden()
                    .accessibilityHidden(true)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.width
                    } action: {
                        widest = $0
                    }
                }
        }
    }

    /// The list's maximum: the theme's row count, and within `room` what the title and the field leave (at least two
    /// rows, so a cramped menu still shows where it scrolls).
    private var listMax: CGFloat {
        let metrics = RowMetrics(theme: theme)
        let inset = 2 * theme.length("row.inset")
        let rows = metrics.height(rows: theme.number("menu.rows.max")) + inset
        guard let room else { return rows }
        let chrome = titleHeight + (searchable ? fieldHeight + theme.borderWidth : 0)
        return Swift.min(rows, Swift.max(metrics.height(rows: 2) + inset, room - chrome))
    }

    private var shown: [MenuEntry] {
        query.isEmpty ? entries : FuzzyMatch.rank(entries, query: query, title: \.searched)
    }

    private func move(_ offset: Int) -> KeyPress.Result {
        guard !shown.isEmpty else { return .handled }
        selected = min(max(selected + offset, 0), shown.count - 1)
        return .handled
    }

    private func run(_ entry: MenuEntry) {
        close()
        entry.run()
    }

    /// The list as a focus target, only when it has no field.
    private struct ListFocus: ViewModifier {
        let enabled: Bool
        var focus: FocusState<MenuFocus?>.Binding

        func body(content: Content) -> some View {
            if enabled {
                content.focusable().focusEffectDisabled().focused(focus, equals: .list)
            } else {
                content
            }
        }
    }
}
