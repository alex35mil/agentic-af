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
    public let run: @MainActor () -> Void

    public init(
        _ title: String, id: String? = nil, systemImage: String? = nil, keymapAction: AppAction? = nil,
        destructive: Bool = false, run: @escaping @MainActor () -> Void
    ) {
        self.id = id ?? title
        self.title = title
        self.systemImage = systemImage
        self.keymapAction = keymapAction
        self.destructive = destructive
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

    public init(
        id: String, title: String, subtitle: String? = nil, systemImage: String? = nil,
        accessories: [SelectorAccessory] = [], keywords: [String] = [], actions: [SelectorAction]
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.accessories = accessories
        self.keywords = keywords
        self.actions = actions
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
    /// The rows come from elsewhere (a host search): the query is handed over as it's typed, and the rows shown as
    /// given.
    case remote(placeholder: String? = nil, changed: @MainActor (String) -> Void)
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

    public init(
        title: String, placeholder: String = "Search…", sections: [SelectorSection], search: SelectorSearch = .local,
        status: SelectorStatus = .ready, menu: [SelectorAction]? = nil, empty: String = "No matches"
    ) {
        self.title = title
        self.placeholder = placeholder
        self.sections = sections
        self.search = search
        self.status = status
        self.menu = menu
        self.empty = empty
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
        case .remote:
            return page.sections.filter { !$0.items.isEmpty }
        case .local where trimmed.isEmpty:
            return page.sections.filter { !$0.items.isEmpty }
        case .local:
            // One ranked list: sections stop meaning much once the user narrows by name.
            let all = page.sections.flatMap(\.items)
            let ranked = all.enumerated()
                .compactMap { offset, item -> (SelectorItem, Int, Int)? in
                    let scores = ([item.title] + item.keywords).compactMap { FuzzyMatch.score(trimmed, in: $0) }
                    return scores.max().map { (item, $0, offset) }
                }
                .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.2 < $1.2 }
                .map(\.0)
            return ranked.isEmpty ? [] : [SelectorSection(nil, items: ranked)]
        }
    }

    public var items: [SelectorItem] { shown.flatMap(\.items) }

    public var selected: SelectorItem? {
        items.first { $0.id == selectedID }
    }

    /// The selected row's action for a slot, when it has one.
    public func action(_ slot: SelectorSlot) -> SelectorAction? {
        guard let actions = selected?.actions, actions.indices.contains(slot.rawValue) else { return nil }
        return actions[slot.rawValue]
    }

    // MARK: Changes

    /// Replaces the top page, keeping the query and the selection while the selected row is still listed: a list that
    /// loaded, a host search's results.
    public func update(_ page: SelectorPage) {
        pages[pages.count - 1] = page
        selectFirstIfNeeded()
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
        pages.removeLast()
        setQuietly(restore.query)
        selectedID = restore.selected
        selectFirstIfNeeded()
        return .steppedBack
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
        if !quiet, case .remote(_, let changed) = page.search { changed(query) }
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
