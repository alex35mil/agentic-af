import PitonKit
import SwiftUI

/// A selector, Raycast-style: a search field over sectioned two-line rows, and a footer with the selector's own menu on
/// the left (⇧⌘K, when it has one) and the selected row's primary action and its actions menu (⌘K) on the right. ↑↓
/// move, ↩ runs the first action, ⌘↩ and ⌥↩ the second and third; Esc closes an open menu, else goes back a step,
/// else closes; ⌘W closes. The keys beyond the field's go through the window's `ActionHandler`
/// (`pressInSelector`), which reaches this selector while it's the topmost modal.
///
/// Present it in a `PitonOverlay` (or full-screen on the iPhone) where it joins the modal stack: `close` is what
/// closing does.
struct PitonSelector: View {
    @Bindable var model: SelectorModel
    let close: () -> Void
    @State private var id = UUID()
    @FocusState private var focused: Bool
    @Environment(ActionHandler.self) private var handler
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            PitonSearchField(placeholder: model.page.placeholder, text: $model.query, focused: $focused)
                .onSubmit { model.run(.primary) }
                .onKeyPress(.downArrow) {
                    model.move(1)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    model.move(-1)
                    return .handled
                }
                // On iOS the focused field sees Esc before the window's hidden shortcuts: it goes through the
                // selector's own order here (menu, step, close). The Mac's key monitor sees it first already.
                .onKeyPress(.escape) {
                    _ = handler.pressInSelector(KeyChord(.escape))
                    return .handled
                }
                .padding(.horizontal, theme.space.l)
                .padding(.vertical, theme.space.m)
            PitonDivider()
            content
            PitonDivider()
            footer
        }
        .overlay(alignment: menuAlignment) { menu }
        .modalDismissal(isPresented: true, id: id, close: close)
        .onAppear {
            handler.register(selector: model, id: id, close: close)
            focused = true
        }
        .onDisappear { handler.unregister(selector: id) }
        // The arrows and ↩ are the field's; a menu's are the menu's. Focus returns to the field when one closes.
        .onChange(of: model.menu) { _, menu in
            if menu == nil { focused = true }
        }
    }

    // MARK: Rows

    @ViewBuilder private var content: some View {
        let sections = model.shown
        let metrics = RowMetrics(theme: theme)
        let inset = 2 * theme.length("row.inset")
        ScrollViewReader { proxy in
            FittedScroll(
                min: metrics.height(rows: theme.number("selector.rows.min")) + inset,
                max: metrics.height(rows: theme.number("selector.rows.max")) + inset
            ) {
                VStack(alignment: .leading, spacing: 0) {
                    if case .failed(let message) = model.page.status {
                        PitonBanner(message, role: .danger)
                            .padding(.horizontal, theme.space.m)
                            .padding(.vertical, theme.space.s)
                    }
                    ForEach(sections) { section in
                        if let title = section.title {
                            SectionLabel(title)
                                .padding(.horizontal, theme.space.l)
                                .padding(.top, theme.space.m)
                                .padding(.bottom, theme.space.xs)
                        }
                        ForEach(section.items) { item in
                            row(item).id(item.id)
                        }
                    }
                }
                .padding(.vertical, theme.length("row.inset"))
            }
            .overlay {
                if sections.isEmpty { placeholder }
            }
            .onChange(of: model.selectedID) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private func row(_ item: SelectorItem) -> some View {
        Button {
            model.select(item.id)
            model.run(.primary)
        } label: {
            PitonRow(
                item.title, subtitle: item.subtitle, systemImage: item.systemImage,
                selected: item.id == model.selectedID,
                highlight: highlight(item.title)
            ) {
                ForEach(Array(item.accessories.enumerated()), id: \.offset) { _, accessory in
                    self.accessory(accessory)
                }
            }
        }
        .buttonStyle(.plain)
        #if os(macOS)
            .onHover { inside in
                if inside { model.select(item.id) }
            }
        #endif
    }

    @ViewBuilder private func accessory(_ accessory: SelectorAccessory) -> some View {
        switch accessory {
        case .text(let text):
            Text(text).font(theme.typography.data(.caption)).foregroundStyle(theme.dim).lineLimit(1)
        case .badge(let text, let tone):
            PitonBadge(text, role: Role(tone))
        case .keys(let sequence):
            PitonKeycap(sequence)
        }
    }

    @ViewBuilder private var placeholder: some View {
        switch model.page.status {
        case .loading:
            ProgressView().controlSize(.small).padding(theme.space.xl)
        case .ready, .failed:
            Text(model.page.empty)
                .font(theme.typography.content(.footnote))
                .foregroundStyle(theme.dim)
                .padding(theme.space.xl)
        }
    }

    /// The characters of `title` the query matched, in order: what a local search ranked by.
    private func highlight(_ title: String) -> [String.Index] {
        let query = model.query.lowercased().filter { !$0.isWhitespace }
        guard !query.isEmpty, case .local = model.page.search else { return [] }
        var found: [String.Index] = []
        var index = title.startIndex
        for wanted in query {
            guard let match = title[index...].firstIndex(where: { $0.lowercased() == String(wanted) }) else {
                return []
            }
            found.append(match)
            index = title.index(after: match)
        }
        return found
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: theme.space.m) {
            if model.page.menu != nil {
                Button {
                    model.open(.selector)
                } label: {
                    HStack(spacing: theme.space.xs) {
                        Image(systemName: "line.3.horizontal")
                        PitonActionKeycap(action: .selectorMenu, path: KeymapContext.selector.path)
                    }
                }
                .buttonStyle(PitonButton(.ghost, role: .quiet, size: .s))
                .help("Show Menu")
            }
            Text(model.trail.joined(separator: "  ›  "))
                .font(theme.typography.content(.footnote))
                .foregroundStyle(theme.dim)
                .lineLimit(1)
            Spacer(minLength: theme.space.m)
            if let primary = model.action(.primary) {
                Button {
                    model.run(.primary)
                } label: {
                    HStack(spacing: theme.space.xs) {
                        Text(primary.title)
                        PitonKeycap(KeyChord(.return))
                    }
                }
                .buttonStyle(PitonButton(.ghost, size: .s))
            }
            if let actions = model.selected?.actions, actions.count > 1 {
                PitonDivider().frame(width: theme.borderWidth, height: theme.space.l)
                Button {
                    model.open(.actions)
                } label: {
                    HStack(spacing: theme.space.xs) {
                        Text("Actions")
                        PitonActionKeycap(action: .selectorActions, path: KeymapContext.selector.path)
                    }
                }
                .buttonStyle(PitonButton(.ghost, role: .quiet, size: .s))
            }
        }
        .padding(.horizontal, theme.space.m)
        .padding(.vertical, theme.space.s)
    }

    // MARK: Menus

    private var menuAlignment: Alignment {
        switch model.menu {
        case .selector: .bottomLeading
        case .actions, nil: .bottomTrailing
        }
    }

    @ViewBuilder private var menu: some View {
        if let open = model.menu {
            PitonMenuList(
                entries: model.menuEntries.enumerated().map { index, action in
                    MenuEntry(
                        id: action.id, title: action.title, systemImage: action.systemImage,
                        shortcut: shortcut(for: action, at: index, in: open),
                        role: action.destructive ? .danger : .quiet, run: action.run)
                },
                title: open == .actions ? model.selected?.title : model.page.title,
                close: { model.closeMenu() }
            )
            .frame(maxWidth: 320)
            .padding(theme.space.s)
            .padding(.bottom, theme.space.xl)
        }
    }

    /// The key a menu entry runs on: a row's first three are the slots (↩, ⌘↩, ⌥↩); else the entry's own keymap
    /// action's binding, when it has one.
    private func shortcut(for action: SelectorAction, at index: Int, in menu: SelectorModel.Menu) -> KeySequence? {
        let path = KeymapContext.selector.path
        if case .actions = menu {
            switch SelectorSlot(rawValue: index) {
            case .primary: return KeySequence(KeyChord(.return))
            case .secondary: return handler.keymap.sequences(for: .selectorSecondary, on: path).first?.sequence
            case .tertiary: return handler.keymap.sequences(for: .selectorTertiary, on: path).first?.sequence
            case nil: break
            }
        }
        return action.keymapAction.flatMap { handler.keymap.sequences(for: $0, on: handler.path).first?.sequence }
    }
}

extension Role {
    /// A selector badge's tone as a role.
    init(_ tone: SelectorTone) {
        switch tone {
        case .accent: self = .accent
        case .success: self = .success
        case .info: self = .info
        case .warning: self = .warning
        case .danger: self = .danger
        case .quiet: self = .quiet
        }
    }
}
