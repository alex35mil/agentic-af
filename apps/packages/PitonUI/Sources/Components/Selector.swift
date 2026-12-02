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
    /// The height the whole selector may take (a tall page grows into it); nil: only the theme's row count.
    var room: CGFloat?
    /// The field's and the footer's heights together, measured: what a tall page's list leaves room for.
    @State private var chrome: CGFloat = 0
    @State private var fieldHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    /// Where the pointer last was over a row, in the window: a row that moves under it doesn't count as hovering.
    @State private var pointer: CGPoint?
    @State private var id = UUID()
    @FocusState private var focused: Bool
    @Environment(ActionHandler.self) private var handler
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            PitonSearchField(placeholder: model.page.placeholder, text: $model.query, focus: $focused, equals: true)
                .onSubmit { model.run(.primary) }
                .onKeyPress(.downArrow) {
                    model.move(1)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    model.move(-1)
                    return .handled
                }
                // A tree row's → and ← open and close it while the query is empty; otherwise they're the caret's.
                .onKeyPress(.rightArrow) { model.toggle(open: true) ? .handled : .ignored }
                .onKeyPress(.leftArrow) { model.toggle(open: false) ? .handled : .ignored }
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
            PitonDivider()
            content
            PitonDivider()
            footer
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    footerHeight = $0
                }
        }
        .onChange(of: fieldHeight + footerHeight, initial: true) { _, total in
            chrome = total + 2 * theme.borderWidth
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
        let rowsMax = metrics.height(rows: theme.number("selector.rows.max")) + inset
        ScrollViewReader { proxy in
            FittedScroll(
                min: metrics.height(rows: theme.number("selector.rows.min")) + inset,
                max: listMax(rows: rowsMax)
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

    /// The list's maximum: the theme's row count, or for a tall page what the room leaves after the field and footer
    /// (never less than the row count).
    private func listMax(rows: CGFloat) -> CGFloat {
        switch (model.page.height, room) {
        case (.rows, _), (.window, nil): rows
        case (.window, let room?): Swift.max(rows, room - chrome)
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
        #if os(macOS)
            // Hovering selects only when the pointer moves: rows that shift under a still pointer (a folder opening
            // above) don't take the selection from the keys.
            .onContinuousHover(coordinateSpace: .global) { phase in
                switch phase {
                case .active(let location):
                    guard location != pointer else { return }
                    pointer = location
                    model.select(item.id)
                case .ended:
                    break
                }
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

    /// The characters of `text` the query matched, as the local search's best match found them; none without a query
    /// or a match.
    private func highlight(_ text: String) -> [String.Index] {
        guard case .local = model.page.search else { return [] }
        return FuzzyMatch.matched(model.query, in: text) ?? []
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
                // A tall page takes up to the theme's share of the window, its offset from the top included.
                PitonSelector(
                    model: model, close: close,
                    room: window.size.height * theme.number("selector.tall.height")
                        - theme.length("overlay.offset"))
            }
        }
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
