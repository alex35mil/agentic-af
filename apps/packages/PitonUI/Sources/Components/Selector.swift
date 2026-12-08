import PitonKit
import SwiftUI

/// A selector, Raycast-style: a search field over sectioned two-line rows, and a footer with the selector's own menu on
/// the left (⇧⌘K, when it has one) and the selected row's primary action and its actions menu (⌘K) on the right. ↑↓
/// move, ↩ runs the first action, ⌘↩ and ⌥↩ the second and third; Esc closes an open menu, else goes back a step,
/// else closes; ⌘W closes. The keys beyond the field's go through the window's `ActionHandler`
/// (`pressInSelector`), which reaches this selector while it's the topmost modal.
///
/// Present it in a `SelectorOverlay` (or full-screen on the iPhone) where it joins the modal stack: `close` is what
/// closing does. The search field holds focus while no menu is open: anything that takes it gives it back.
struct PitonSelector: View {
    @Bindable var model: SelectorModel
    let close: () -> Void
    /// The height the whole selector may take: its list grows with its rows into it, then scrolls.
    let room: CGFloat
    /// The field's and the footer's heights together, measured: what a tall page's list leaves room for.
    @State private var chrome: CGFloat = 0
    @State private var fieldHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    /// The selector's own height, measured: an open menu fits in it and the space above it.
    @State private var height: CGFloat = 0
    @State private var id = UUID()
    @FocusState private var focused: Bool
    @Environment(ActionHandler.self) private var handler
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .leading) {
                // Hidden while a query is typed: the search covers every tab's rows. Their height stays, under the
                // field and taking no width, so the row (the tabs are taller than the field) keeps its height while the
                // field, and its clear button, take the whole width.
                if let tabs = model.page.tabs, model.tabs == nil {
                    SelectorTabsView(tabs: tabs)
                        .hidden()
                        .frame(width: 0, alignment: .leading)
                        .accessibilityHidden(true)
                }
                HStack(spacing: theme.space.m) {
                    PitonSearchField(
                        placeholder: model.page.placeholder, text: $model.query, focus: $focused, equals: true)
                    if let tabs = model.tabs {
                        SelectorTabsView(tabs: tabs)
                    }
                }
            }
            .onSubmit { model.run(.primary) }
            .onKeyPress(.downArrow) {
                model.move(1)
                return .handled
            }
            .onKeyPress(.upArrow) {
                model.move(-1)
                return .handled
            }
            // → and ← with no query: a tree row opens or closes, else the tabs switch; with one, they're the caret's.
            .onKeyPress(.rightArrow) { model.horizontal(forward: true) ? .handled : .ignored }
            .onKeyPress(.leftArrow) { model.horizontal(forward: false) ? .handled : .ignored }
            // On iOS the focused field sees Esc before the window's hidden shortcuts: it goes through the
            // selector's own order here (menu, step, close). The Mac's key monitor sees it first already.
            .onKeyPress(.escape) {
                _ = handler.pressInSelector(KeyChord(.escape))
                return .handled
            }
            .padding(.horizontal, theme.space.l)
            .padding(.vertical, theme.space.m)
            .onGeometryChange(for: CGFloat.self) {
                $0.size.height
            } action: {
                fieldHeight = $0
            }
            // The rule under the field is the progress line: it sweeps while the selector waits on the host.
            PitonProgressBar(active: model.busy)
            content
            PitonDivider()
            footer
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    footerHeight = $0
                }
        }
        .onGeometryChange(for: CGFloat.self) {
            $0.size.height
        } action: {
            height = $0
        }
        .onChange(of: fieldHeight + footerHeight, initial: true) { _, total in
            // The progress line (at least 2 pt) and the rule above the footer.
            chrome = total + Swift.max(theme.borderWidth, 2) + theme.borderWidth
        }
        // A click outside an open menu closes it.
        .overlay {
            if model.menu != nil {
                Color.clear.contentShape(Rectangle()).onTapGesture { model.closeMenu() }
            }
        }
        .overlay(alignment: menuAlignment) { menu }
        .modalDismissal(isPresented: true, id: id, close: close)
        .onAppear {
            handler.register(selector: model, id: id, close: close)
            takeFocus()
        }
        .onDisappear { handler.unregister(selector: id) }
        // The arrows and ↩ are the field's; a menu's are the menu's. An open menu's field takes focus: this field lets
        // it go (two fields claiming focus, the outer one wins). Focus returns here when the menu closes, and whenever
        // something else takes it while no menu is open.
        .onChange(of: model.menu) { _, menu in
            switch menu {
            case .some: focused = false
            case nil: takeFocus()
            }
        }
        .onChange(of: focused) { _, now in
            if !now, model.menu == nil { takeFocus() }
        }
        // Back on top (a sheet over it closed): the field again.
        .onChange(of: handler.modals.topID) { _, top in
            if top == id, model.menu == nil { takeFocus() }
        }
    }

    /// Focuses the field now and once more after this update (on appear the field may not be in the window yet),
    /// while this selector is on top: a sheet over it (a trust question) keeps its own focus.
    private func takeFocus() {
        // Before it has joined the stack (on appear) it's about to be on top.
        guard handler.modals.topID == id || handler.modals.topID == nil else { return }
        focused = true
        Task { @MainActor in
            guard handler.modals.topID == id, model.menu == nil else { return }
            focused = true
        }
    }

    // MARK: Rows

    @ViewBuilder private var content: some View {
        let sections = model.shown
        let metrics = RowMetrics(theme: theme)
        let inset = 2 * theme.length("row.inset")
        let rowsMin = metrics.height(rows: theme.number("selector.rows.min")) + inset
        ScrollViewReader { proxy in
            FittedScroll(min: rowsMin, max: listMax(min: rowsMin)) {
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

    /// The list's maximum: what the room leaves after the field and the footer, never less than its minimum.
    private func listMax(min: CGFloat) -> CGFloat {
        Swift.max(min, room - chrome)
    }

    private func row(_ item: SelectorItem) -> some View {
        Button {
            model.select(item.id)
            model.run(.primary)
        } label: {
            PitonRow(
                item.title, subtitle: item.subtitle, systemImage: item.systemImage,
                selected: item.id == model.selectedID,
                highlight: highlight(item.title),
                // A row found by its path (not its name): the path's matched characters.
                subtitleHighlight: highlight(item.title).isEmpty ? item.subtitle.map(highlight) ?? [] : []
            ) {
                ForEach(Array(item.accessories.enumerated()), id: \.offset) { _, accessory in
                    self.accessory(accessory)
                }
            }
            .tree(model.query.isEmpty ? item.tree : nil) {
                model.select(item.id)
                switch item.tree?.kind {
                case .branch(let open): model.toggle(open: !open)
                case .leaf, nil: break
                }
            }
        }
        .buttonStyle(.plain)
        .focusable(false)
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
            Text("Loading\u{2026}")
                .font(theme.typography.content(.footnote))
                .foregroundStyle(theme.dim)
                .padding(theme.space.xl)
        case .ready, .failed:
            // Centered in the list: a search that found nothing says so; an empty list says why (the page's text).
            if model.query.trimmingCharacters(in: .whitespaces).isEmpty {
                PitonEmptyState(model.page.empty, systemImage: "tray", size: .compact)
            } else {
                PitonEmptyState("No results", systemImage: "magnifyingglass", size: .compact)
            }
        }
    }

    /// The characters of `text` the query matched, as the ranking's best match found them; none without a query or a
    /// match (a row the host found by its own search may not match by characters at all).
    private func highlight(_ text: String) -> [String.Index] {
        FuzzyMatch.matched(model.query, in: text) ?? []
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
                .focusable(false)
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
                .focusable(false)
            }
            if let actions = model.selected?.actions, actions.count > 1 {
                PitonDivider(axis: .vertical).frame(height: theme.space.l)
                Button {
                    model.open(.actions)
                } label: {
                    HStack(spacing: theme.space.xs) {
                        Text("Actions")
                        PitonActionKeycap(action: .selectorActions, path: KeymapContext.selector.path)
                    }
                }
                .buttonStyle(PitonButton(.ghost, role: .quiet, size: .s))
                .focusable(false)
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
                        role: action.destructive ? .danger : .quiet, section: action.group, run: action.run)
                },
                title: open == .actions ? model.selected?.title : model.page.title,
                search: .always,
                // Anchored above the footer, it grows up: it may rise past the selector's top into the space over it
                // (`overlay.offset`, below the window's toolbar), never under the toolbar.
                room: height + theme.length("overlay.offset") - theme.space.xl - 2 * theme.space.s,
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
        // The untitled group comes first and fills the slots; a grouped action has only its own keymap action's key.
        if case .actions = menu, action.group == nil {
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

/// A selector over the window (`PitonOverlay`): a click on the scrim closes the selector's open menu first, like Esc,
/// and the selector once none is open.
struct SelectorOverlay: View {
    let model: SelectorModel
    let close: () -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        GeometryReader { window in
            PitonOverlay {
                switch model.menu {
                case .some: model.closeMenu()
                case nil: close()
                }
            } content: {
                // Up to the theme's share of the window, its offset from the top included.
                PitonSelector(
                    model: model, close: close,
                    room: window.size.height * theme.number("selector.height") - theme.length("overlay.offset"))
            }
        }
    }
}

/// A page's tabs next to the field: the current one highlighted, a click switches. ← and → cycle them with no query
/// (`SelectorModel.horizontal`); the keycaps say so.
private struct SelectorTabsView: View {
    let tabs: SelectorTabs
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: theme.space.xs) {
            ForEach(tabs.tabs) { tab in
                let current = tab.id == tabs.current
                Button {
                    if !current { tabs.switched(tab.id) }
                } label: {
                    Text(tab.title)
                        .font(theme.typography.content(.footnote))
                        .foregroundStyle(current ? theme.text : theme.dim)
                        .padding(.horizontal, theme.space.s)
                        .padding(.vertical, theme.space.xs)
                        .background {
                            if current {
                                PitonShape(.s, in: theme).fill(theme.color("row.selected.background"))
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .accessibilityAddTraits(current ? .isSelected : [])
            }
            PitonKeycap(KeySequence(KeyChord(.left)))
            PitonKeycap(KeySequence(KeyChord(.right)))
                .help("← and → switch")
        }
        .fixedSize()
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
