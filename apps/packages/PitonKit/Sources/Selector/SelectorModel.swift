import Foundation
import Observation

/// One thing a selector's row or menu can do: a title, an optional symbol and keymap action (whose binding its keycap
/// shows), and what it runs. A row's actions in order fill the selector's slots: the first runs on ↩, the second on
/// the `selector_secondary` binding (⌘↩), the third on `selector_tertiary` (⌥↩); all are in its ⌘K menu.
public struct SelectorAction: Identifiable {
    public let id: String
    public let title: String
    public var systemImage: String?
    /// The keymap action this runs, when it has one outside the slots: its own binding shows next to it.
    public var keymapAction: AppAction?
    /// A destructive action is drawn as one.
    public var destructive: Bool
    /// The menu group it's listed under (Copy); nil: the first, untitled one, whose actions fill the slots (↩, ⌘↩, ⌥↩).
    /// A grouped action runs from ⌘K only.
    public var group: String?
    public let run: @MainActor () -> Void

    public init(
        _ title: String, id: String? = nil, systemImage: String? = nil, keymapAction: AppAction? = nil,
        destructive: Bool = false, group: String? = nil, run: @escaping @MainActor () -> Void
    ) {
        self.id = id ?? title
        self.title = title
        self.systemImage = systemImage
        self.keymapAction = keymapAction
        self.destructive = destructive
        self.group = group
        self.run = run
    }
}

/// A row of a selector: a primary line, an optional secondary line under it, trailing details, the words a search
/// matches besides the title, and its actions (the first is ↩'s).
public struct SelectorItem: Identifiable {
    public let id: String
    public let title: String
    public var subtitle: String?
    public var systemImage: String?
    public var accessories: [SelectorAccessory]
    public var keywords: [String]
    public var actions: [SelectorAction]
    /// Where the row sits in a tree, for a page that shows one; nil for a flat list.
    public var tree: SelectorTreePlace?
    /// When it's listed: always, only without a query, or only in a search's results.
    public var visibility: SelectorVisibility

    public init(
        id: String, title: String, subtitle: String? = nil, systemImage: String? = nil,
        accessories: [SelectorAccessory] = [], keywords: [String] = [], actions: [SelectorAction],
        tree: SelectorTreePlace? = nil, visibility: SelectorVisibility = .always
    ) {
        self.visibility = visibility
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.accessories = accessories
        self.keywords = keywords
        self.actions = actions
        self.tree = tree
    }
}

/// When a row is listed.
public enum SelectorVisibility: Equatable, Sendable {
    case always
    /// Without a query only: a tree's folders, a tree's copy of a row listed elsewhere on the page.
    case browsing
    /// In a search's results only: a row under a closed tree branch.
    case searching
}

/// A tree row's place: how deep it is, the row it's under, and whether it's a branch (open or closed) or a leaf. On a
/// branch → opens it and ← closes it; on a leaf ← selects its parent.
public struct SelectorTreePlace: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case branch(open: Bool)
        case leaf
    }

    public let depth: Int
    public let parent: String?
    public let kind: Kind

    public init(depth: Int, parent: String?, kind: Kind) {
        self.depth = depth
        self.parent = parent
        self.kind = kind
    }
}

/// A row's trailing detail.
public enum SelectorAccessory: Hashable, Sendable {
    case text(String)
    /// A short label in a status's color.
    case badge(String, SelectorTone)
    /// A keymap sequence, as keycaps.
    case keys(KeySequence)
}

/// A badge's color: the theme's roles.
public enum SelectorTone: Hashable, Sendable {
    case accent, success, info, warning, danger, quiet
}

/// A titled group of rows. A nil title is an untitled group.
public struct SelectorSection: Identifiable {
    public var id: String { title ?? "" }
    public let title: String?
    public let items: [SelectorItem]

    public init(_ title: String?, items: [SelectorItem]) {
        self.title = title
        self.items = items
    }
}

/// How a selector searches.
public enum SelectorSearch {
    /// The selector ranks its own rows by the query (`FuzzyMatch` over titles and keywords).
    case local
    /// The same ranking, and the query handed over as it's typed (a host search after a pause): what the owner finds
    /// comes back as `found`, listed under the page's matches. Each row shows once: a found row the ranking already
    /// lists stays there; one the page has but the query doesn't match by characters (a pasted link) is listed with the
    /// found ones.
    case combined(found: SelectorSection?, changed: @MainActor (String) -> Void)
}

/// One of a page's tabs: two or more views of the same rows (a tracker's Priority and Recent), switched in place.
public struct SelectorTab: Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

/// A page's tabs: which there are, the one shown, and what switching does (its owner redraws the page).
public struct SelectorTabs {
    public let tabs: [SelectorTab]
    public let current: String
    public let switched: @MainActor (String) -> Void

    public init(_ tabs: [SelectorTab], current: String, switched: @escaping @MainActor (String) -> Void) {
        self.tabs = tabs
        self.current = current
        self.switched = switched
    }
}

/// What a selector shows in place of rows.
public enum SelectorStatus: Equatable, Sendable {
    case ready
    case loading
    /// The rows couldn't be loaded: why. Rows given anyway (a part that loaded) still show under it.
    case failed(String)
}

/// One screen of a selector: its title (the footer shows it, and where it is in the steps), the search field's
/// placeholder, its sections, how it searches, its status, and its own menu (⇧⌘K), when it has one.
public struct SelectorPage {
    public let title: String
    public var placeholder: String
    public var sections: [SelectorSection]
    public var search: SelectorSearch
    public var status: SelectorStatus
    /// What the selector offers besides the rows: filters, another list, a folder browser. Nil: no menu.
    public var menu: [SelectorAction]?
    /// Shown when nothing matches or there's nothing to list.
    public var empty: String
    /// Runs when the page is left by going back (Esc, or a pop to the root): an owner's state that the page stood
    /// for goes back too.
    public var left: (@MainActor () -> Void)?
    /// A tree page's branch opened (true) or closed (false) by id: its owner redraws the page.
    public var toggle: (@MainActor (String, Bool) -> Void)?
    /// Views of its rows to switch between (← → with no query), shown next to the field until a query is typed; nil:
    /// none.
    public var tabs: SelectorTabs?

    public init(
        title: String, placeholder: String = "Search…", sections: [SelectorSection], search: SelectorSearch = .local,
        status: SelectorStatus = .ready, menu: [SelectorAction]? = nil, empty: String = "No matches",
        left: (@MainActor () -> Void)? = nil, toggle: (@MainActor (String, Bool) -> Void)? = nil,
        tabs: SelectorTabs? = nil
    ) {
        self.toggle = toggle
        self.tabs = tabs
        self.title = title
        self.placeholder = placeholder
        self.sections = sections
        self.search = search
        self.status = status
        self.menu = menu
        self.empty = empty
        self.left = left
    }
}

/// Which slot a key fills: a row's first, second, or third action.
public enum SelectorSlot: Int, Sendable, CaseIterable {
    case primary = 0
    case secondary, tertiary
}

/// A selector's state: the query, the selection, the open menu, and the stack of pages (a step pushes one; back pops
/// it). The view draws it and sends keys; every decision about what a key does is here.
@MainActor
@Observable
public final class SelectorModel {
    /// What's open over the rows.
    public enum Menu: Equatable, Sendable {
        /// The selected row's actions (⌘K).
        case actions
        /// The selector's own menu (⇧⌘K).
        case selector
    }

    /// Where Esc goes, in order: an open menu closes; else a step goes back; else the selector closes.
    public enum Back: Equatable, Sendable {
        case closedMenu, steppedBack, close
    }

    public var query = "" {
        didSet { if query != oldValue { queryChanged() } }
    }
    /// The selected row's id: kept across a page's updates while it's still listed.
    public private(set) var selectedID: String?
    public private(set) var menu: Menu?
    /// Its owner is waiting on something the page doesn't show (opening a project): the selector shows it's busy, as
    /// it does while the page is loading.
    public var working = false

    /// Whether the selector shows it's busy: its owner is working, or the page is loading.
    public var busy: Bool {
        switch page.status {
        case .loading: true
        case .ready, .failed: working
        }
    }
    /// The pages, root first: the top one shows.
    public private(set) var pages: [SelectorPage]
    /// Each pushed page's query and selection, restored when it's popped back to.
    private var saved: [(query: String, selected: String?)] = []

    public init(_ root: SelectorPage) {
        pages = [root]
        selectFirstIfNeeded()
    }

    public var page: SelectorPage { pages[pages.count - 1] }

    /// The steps so far, root first: the footer's breadcrumb.
    public var trail: [String] { pages.map(\.title) }

    /// The rows the page shows now: ranked by the query (titles and keywords) for a local search, as given otherwise.
    /// A section that matches nothing is left out.
    public var shown: [SelectorSection] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        switch page.search {
        case .local where trimmed.isEmpty, .combined where trimmed.isEmpty:
            return page.sections
                .map { section in
                    SelectorSection(
                        section.title,
                        items: section.items.filter { item in
                            switch item.visibility {
                            case .always, .browsing: true
                            case .searching: false
                            }
                        })
                }
                .filter { !$0.items.isEmpty }
        case .local:
            let ranked = ranked(trimmed)
            return ranked.isEmpty ? [] : [SelectorSection(nil, items: ranked)]
        case .combined(let found, _):
            // The page's rows that match, then what the owner found that they don't already show.
            let ranked = ranked(trimmed)
            let matched = Set(ranked.map(\.id))
            let more = (found?.items ?? []).filter { !matched.contains($0.id) }
            return [
                ranked.isEmpty ? nil : SelectorSection(nil, items: ranked),
                more.isEmpty ? nil : SelectorSection(found?.title, items: more),
            ].compactMap { $0 }
        }
    }

    /// The page's rows the query matches, best first, as one list: sections stop meaning much once the user narrows
    /// by name. A title match ranks above any keyword match (a project's name above its folder path); a row listed in
    /// two sections shows once, where it's first.
    private func ranked(_ query: String) -> [SelectorItem] {
        var seen = Set<String>()
        let all = page.sections.flatMap(\.items).filter { item in
            switch item.visibility {
            case .always, .searching: seen.insert(item.id).inserted
            case .browsing: false
            }
        }
        return all.enumerated()
            .compactMap { offset, item -> (SelectorItem, Int, Int)? in
                if let title = FuzzyMatch.score(query, in: item.title) { return (item, 1_000 + title, offset) }
                let keywords = item.keywords.compactMap { FuzzyMatch.score(query, in: $0) }
                return keywords.max().map { (item, $0, offset) }
            }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.2 < $1.2 }
            .map(\.0)
    }

    /// The page's tabs as shown: only without a query. A search covers every tab's rows, so they don't apply then.
    public var tabs: SelectorTabs? {
        query.trimmingCharacters(in: .whitespaces).isEmpty ? page.tabs : nil
    }

    /// → (`forward`) and ← with no query: a tree row opens or closes, else the page's next or previous tab shows
    /// (wrapping). False when the key isn't the page's (with a query, they move the field's caret).
    @discardableResult
    public func horizontal(forward: Bool) -> Bool {
        toggle(open: forward) || cycleTab(forward: forward)
    }

    private func cycleTab(forward: Bool) -> Bool {
        guard menu == nil, let tabs, tabs.tabs.count > 1,
            let index = tabs.tabs.firstIndex(where: { $0.id == tabs.current })
        else { return false }
        let count = tabs.tabs.count
        tabs.switched(tabs.tabs[(index + (forward ? 1 : count - 1)) % count].id)
        return true
    }

    public var items: [SelectorItem] { shown.flatMap(\.items) }

    public var selected: SelectorItem? {
        items.first { $0.id == selectedID }
    }

    /// The selected row's action for a slot, when it has one.
    public func action(_ slot: SelectorSlot) -> SelectorAction? {
        // Only the untitled group fills the slots: a grouped action (Copy) is in ⌘K only.
        guard let actions = selected?.actions.filter({ $0.group == nil }), actions.indices.contains(slot.rawValue)
        else { return nil }
        return actions[slot.rawValue]
    }

    // MARK: Changes

    /// Replaces the top page, keeping the query and the selection while the selected row is still listed: a list that
    /// loaded, a host search's results.
    public func update(_ page: SelectorPage) {
        pages[pages.count - 1] = page
        selectFirstIfNeeded()
    }

    /// Replaces the page at `depth` (0 is the root), when it's still open: what loaded for a page arrives after the
    /// user may have stepped elsewhere. False when that page is gone.
    @discardableResult
    public func update(_ page: SelectorPage, depth: Int) -> Bool {
        guard pages.indices.contains(depth) else { return false }
        pages[depth] = page
        if depth == pages.count - 1 { selectFirstIfNeeded() }
        return true
    }

    /// The action that runs `keymapAction` (one with its own binding): the selected row's (beyond the slots), else the
    /// page's own menu's (Change Project), when either has one.
    public func action(for keymapAction: AppAction) -> SelectorAction? {
        selected?.actions.first { $0.keymapAction == keymapAction }
            ?? page.menu?.first { $0.keymapAction == keymapAction }
    }

    /// Runs the selected row's action for `keymapAction`; false when it has none.
    @discardableResult
    public func run(_ keymapAction: AppAction) -> Bool {
        guard let action = action(for: keymapAction) else { return false }
        menu = nil
        action.run()
        return true
    }

    /// Opens a step over the current page: its own query and selection; back returns to this one's.
    public func push(_ page: SelectorPage) {
        saved.append((query, selectedID))
        menu = nil
        pages.append(page)
        setQuietly("")
        selectedID = nil
        selectFirstIfNeeded()
    }

    /// Esc: closes an open menu, else goes back a step, else says the selector closes.
    public func back() -> Back {
        if menu != nil {
            menu = nil
            return .closedMenu
        }
        guard pages.count > 1, let restore = saved.popLast() else { return .close }
        let leaving = pages.removeLast()
        setQuietly(restore.query)
        selectedID = restore.selected
        selectFirstIfNeeded()
        leaving.left?()
        return .steppedBack
    }

    /// Back to the first page, leaving every step (each one's `left` runs, the top one first); selects `id` there when
    /// it's listed.
    public func popToRoot(selecting id: String? = nil) {
        menu = nil
        while pages.count > 1 {
            _ = back()
        }
        if let id { select(id) }
    }

    /// → (`open`) and ← on a tree row, while the query is empty (with one, they move the field's caret): on a branch
    /// they open and close it (already so, nothing happens); on a leaf ← selects its parent. False when the key isn't
    /// the tree's.
    @discardableResult
    public func toggle(open: Bool) -> Bool {
        guard query.isEmpty, menu == nil, let item = selected, let place = item.tree, let toggle = page.toggle else {
            return false
        }
        switch (open, place.kind) {
        case (true, .branch(open: false)):
            toggle(item.id, true)
        case (false, .branch(open: true)):
            toggle(item.id, false)
        case (true, .branch(open: true)), (false, .branch(open: false)):
            break
        case (false, .leaf):
            guard let parent = place.parent else { return false }
            select(parent)
        case (true, .leaf):
            return false
        }
        return true
    }

    /// ↑ (-1) and ↓ (+1), stopping at the ends.
    public func move(_ offset: Int) {
        let ids = items.map(\.id)
        guard !ids.isEmpty else { return }
        let index = selectedID.flatMap { ids.firstIndex(of: $0) } ?? 0
        selectedID = ids[min(max(index + offset, 0), ids.count - 1)]
    }

    public func select(_ id: String) {
        guard items.contains(where: { $0.id == id }) else { return }
        selectedID = id
    }

    /// Opens a menu: the row's actions need a selected row with more than one, the selector's needs one. False when
    /// there's nothing to open.
    @discardableResult
    public func open(_ which: Menu) -> Bool {
        switch which {
        case .actions:
            guard let actions = selected?.actions, !actions.isEmpty else { return false }
        case .selector:
            guard let menu = page.menu, !menu.isEmpty else { return false }
        }
        menu = menu == which ? nil : which
        return true
    }

    public func closeMenu() { menu = nil }

    /// The entries of the open menu.
    public var menuEntries: [SelectorAction] {
        switch menu {
        case .actions: selected?.actions ?? []
        case .selector: page.menu ?? []
        case nil: []
        }
    }

    /// Runs the selected row's action in a slot; false when it has none.
    @discardableResult
    public func run(_ slot: SelectorSlot) -> Bool {
        guard let action = action(slot) else { return false }
        menu = nil
        action.run()
        return true
    }

    // MARK: Internals

    private var quiet = false

    /// Sets the query without telling a remote search (a restored step's query was searched already).
    private func setQuietly(_ text: String) {
        quiet = true
        query = text
        quiet = false
    }

    private func queryChanged() {
        if !quiet, case .combined(_, let changed) = page.search { changed(query) }
        // A new query ranks rows anew: the best match is selected.
        selectedID = nil
        selectFirstIfNeeded()
    }

    private func selectFirstIfNeeded() {
        let ids = items.map(\.id)
        if let selectedID, ids.contains(selectedID) { return }
        selectedID = ids.first
    }
}
