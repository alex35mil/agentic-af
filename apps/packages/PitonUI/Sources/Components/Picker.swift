import PitonKit
import SwiftUI

#if os(macOS)
    import AppKit
#endif

/// A picker, Raycast-style: a search field over sectioned two-line rows, and a footer with the picker's own menu on
/// the left (⇧⌘K, when it has one) and the selected row's primary action and its actions menu (⌘K) on the right. ↑↓
/// move; every other key runs what the keymap binds it to on the page and the selected row (`PickerModel`): ↩ is the
/// field's submit, a click runs the ↩ action (⌘- and ⌥-click on the Mac, the ⌘↩ and ⌥↩ ones). Esc closes an open
/// menu, else goes back a step, else closes; ⌘W closes. The keys beyond the field's go through the window's
/// `ActionHandler` (`pressInPicker`), which reaches this picker while it's the topmost modal.
///
/// Present it in a `PickerOverlay` (or full-screen on the iPhone) where it joins the modal stack: `close` is what
/// closing does. The search field holds focus while no menu is open: anything that takes it gives it back.
struct PitonPicker: View {
    @Bindable var model: PickerModel
    let close: () -> Void
    /// The height the whole picker may take: its list grows with its rows into it, then scrolls.
    let room: CGFloat
    /// The field's and the footer's heights together, measured: what a tall page's list leaves room for.
    @State private var chrome: CGFloat = 0
    @State private var fieldHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    /// The picker's own height, measured: an open menu fits in it and the space above it.
    @State private var height: CGFloat = 0
    /// The picker's own width, measured: its menus fit in it.
    @State private var width: CGFloat = 0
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
                    PickerTabsView(tabs: tabs)
                        .hidden()
                        .frame(width: 0, alignment: .leading)
                        .accessibilityHidden(true)
                }
                HStack(spacing: theme.space.m) {
                    PitonSearchField(
                        placeholder: model.page.placeholder, text: $model.query, focus: $focused, equals: true)
                    if let tabs = model.tabs {
                        PickerTabsView(tabs: tabs)
                    }
                }
            }
            .onSubmit { model.submit() }
            .onKeyPress(.downArrow) {
                model.move(1)
                return .handled
            }
            .onKeyPress(.upArrow) {
                model.move(-1)
                return .handled
            }
            // → and ←: what they're bound to (folders, tabs) while it can run; else the caret's. On iOS the field sees
            // them here; the Mac's key monitor sees them first already.
            .onKeyPress(.rightArrow) { handler.pressInPicker(KeyChord(.right)) ? .handled : .ignored }
            .onKeyPress(.leftArrow) { handler.pressInPicker(KeyChord(.left)) ? .handled : .ignored }
            // On iOS the focused field sees Esc before the window's hidden shortcuts: it goes through the
            // picker's own order here (menu, step, close). The Mac's key monitor sees it first already.
            .onKeyPress(.escape) {
                _ = handler.pressInPicker(KeyChord(.escape))
                return .handled
            }
            .padding(.horizontal, theme.space.l)
            .padding(.vertical, theme.space.m)
            .onGeometryChange(for: CGFloat.self) {
                $0.size.height
            } action: {
                fieldHeight = $0
            }
            // The rule under the field is the progress line: it sweeps while the picker waits on the host.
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
        .onGeometryChange(for: CGSize.self) {
            $0.size
        } action: {
            height = $0.height
            width = $0.width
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
            handler.register(picker: model, id: id, close: close)
            takeFocus()
        }
        .onDisappear { handler.unregister(picker: id) }
        // The host's keymap changed (Settings, the file): the picker's keys follow.
        .onChange(of: handler.keymap, initial: true) { _, keymap in model.keymap = keymap }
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
    /// while this picker is on top: a sheet over it (a trust question) keeps its own focus.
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
        let rowsMin = metrics.height(rows: theme.number("picker.rows.min")) + inset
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

    private func row(_ item: PickerItem) -> some View {
        Button {
            model.click(item.id, modifiers: Self.heldModifiers)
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
                model.run(.folderToggle)
            }
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    @ViewBuilder private func accessory(_ accessory: PickerAccessory) -> some View {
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

    /// The modifiers held with a click: ⌘ and ⌥ pick the ⌘↩ and ⌥↩ actions on the Mac (⌃-click is its right click).
    /// iOS reports none to a button.
    private static var heldModifiers: Set<Modifier> {
        #if os(macOS)
            let flags = NSEvent.modifierFlags
            var held: Set<Modifier> = []
            if flags.contains(.command) { held.insert(.command) }
            if flags.contains(.option) { held.insert(.option) }
            if flags.contains(.control) { held.insert(.control) }
            if flags.contains(.shift) { held.insert(.shift) }
            return held
        #else
            return []
        #endif
    }

    // MARK: Footer

    private var footer: some View {
        let keys = model.keys
        return HStack(spacing: theme.space.m) {
            if model.page.menu != nil {
                Button {
                    model.open(.picker)
                } label: {
                    HStack(spacing: theme.space.xs) {
                        Image(systemName: "line.3.horizontal")
                        if let key = keys.key(for: .pickerShowMenu) { PitonKeycap(key) }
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
            if let primary = model.primary {
                Button {
                    if let id = model.selectedID { model.click(id) }
                } label: {
                    HStack(spacing: theme.space.xs) {
                        Text(primary.title)
                        if let key = keys.key(for: primary.action) { PitonKeycap(key) }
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
                        if let key = keys.key(for: .pickerShowActions) { PitonKeycap(key) }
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
        case .picker: .bottomLeading
        case .actions, nil: .bottomTrailing
        }
    }

    /// The width a menu may take inside the picker, once it's measured.
    private var menuRoom: CGFloat {
        width > 0 ? width - 2 * theme.space.s : .infinity
    }

    @ViewBuilder private var menu: some View {
        if let open = model.menu {
            let keys = model.keys
            PitonMenuList(
                entries: model.menuEntries.map { action in
                    MenuEntry(
                        id: action.id, title: action.title, systemImage: action.systemImage,
                        shortcut: keys.key(for: action.action),
                        role: action.destructive ? .danger : .quiet, section: action.group, run: action.run)
                },
                title: open == .actions ? model.selected?.title : model.page.title,
                search: .always,
                // Anchored above the footer, it grows up: it may rise past the picker's top into the space over it
                // (`overlay.offset`, below the window's toolbar), never under the toolbar.
                room: height + theme.length("overlay.offset") - theme.space.xl - 2 * theme.space.s,
                // As wide as its widest entry, within the theme's bounds and the picker: entries read in full.
                width: .fitting(
                    min: Swift.min(theme.length("menu.width.min"), menuRoom),
                    max: Swift.min(theme.length("menu.width.max"), menuRoom)),
                close: { model.closeMenu() }
            )
            .padding(theme.space.s)
            .padding(.bottom, theme.space.xl)
        }
    }

}

/// A picker over the window (`PitonOverlay`): a click on the scrim closes the picker's open menu first, like Esc,
/// and the picker once none is open.
struct PickerOverlay: View {
    let model: PickerModel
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
                PitonPicker(
                    model: model, close: close,
                    room: window.size.height * theme.number("picker.height") - theme.length("overlay.offset"))
            }
        }
    }
}

/// A page's tabs next to the field: the current one highlighted, a click switches. ← and → cycle them with no query
/// (`PickerModel.horizontal`); the keycaps say so.
private struct PickerTabsView: View {
    let tabs: PickerTabs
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
    /// A picker badge's tone as a role.
    init(_ tone: PickerTone) {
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
