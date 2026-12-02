import PitonKit
import SwiftUI

/// One entry of a Piton menu: a title, an optional symbol and keycap, and what it does. `role: .danger` colors it.
struct MenuEntry: Identifiable {
    let id: String
    let title: String
    var systemImage: String?
    var shortcut: KeySequence?
    var role: Role = .quiet
    var section: String?
    let run: () -> Void
}

/// A small searchable list over the content: the theme's overlay surface, a search field once there are enough entries
/// to need one, rows with keycaps. ↑↓ move, ↩ runs, typing searches. The picker's options and the selector's ⌘K and
/// ⇧⌘K menus are these. Closing (Esc, a click outside) is its presenter's.
struct PitonMenuList: View {
    let entries: [MenuEntry]
    var title: String?
    let close: () -> Void
    @State private var query = ""
    @State private var selected = 0
    @FocusState private var focused: Bool
    @Environment(\.theme) private var theme

    /// Above this many entries the list gets a search field.
    private static let searchable = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                Text(title)
                    .font(theme.typography.content(.footnote))
                    .foregroundStyle(theme.dim)
                    .padding(.horizontal, theme.space.m)
                    .padding(.top, theme.space.s)
                    .padding(.bottom, theme.space.xs)
            }
            FittedScroll(
                min: 0,
                max: RowMetrics(theme: theme).height(rows: theme.number("menu.rows.max"))
                    + 2 * theme.length("row.inset")
            ) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, entry in
                        if let section = entry.section, index == 0 || shown[index - 1].section != section {
                            SectionLabel(section).padding(.horizontal, theme.space.m).padding(.top, theme.space.s)
                        }
                        Button {
                            run(entry)
                        } label: {
                            PitonRow(entry.title, systemImage: entry.systemImage, selected: index == selected) {
                                if let shortcut = entry.shortcut { PitonKeycap(shortcut) }
                            }
                            .foregroundStyle(entry.role == .quiet ? theme.text : entry.role.colors(theme).fg)
                        }
                        .buttonStyle(.plain)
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
            if entries.count > Self.searchable {
                PitonDivider()
                PitonSearchField(placeholder: "Search…", text: $query, focused: $focused)
                    .padding(.horizontal, theme.space.m)
                    .padding(.vertical, theme.space.s)
            }
        }
        .frame(minWidth: 240, idealWidth: 300)
        .pitonShape(.m, fill: theme.color("overlay.background"))
        .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onChange(of: query) { selected = 0 }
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

    private var shown: [MenuEntry] {
        query.isEmpty ? entries : FuzzyMatch.rank(entries, query: query, title: \.title)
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
}
