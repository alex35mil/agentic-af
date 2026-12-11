import Foundation
import Observation

/// One thing a picker's row or menu can do: the keymap action it is (its binding is its key, shown on its keycap), the
/// row's title for it, an optional symbol, and what it runs. Every entry is a keymap action; a key runs the selected
/// row's entry for the action bound to it, and does nothing on a row without one.
public struct PickerAction: Identifiable {
    public let action: AppAction
    public let title: String
    public var systemImage: String?
    /// A destructive action is drawn as one.
    public var destructive: Bool
    /// The ⌘K menu group it's listed under (Copy, Links); nil: the first, untitled one. Only groups the menu.
    public var group: String?
    public let run: @MainActor () -> Void

    public var id: String { action.rawValue }

    public init(
        _ action: AppAction, title: String? = nil, systemImage: String? = nil, destructive: Bool = false,
        group: String? = nil, run: @escaping @MainActor () -> Void
    ) {
        self.action = action
        self.title = title ?? action.title
        self.systemImage = systemImage
        self.destructive = destructive
        self.group = group
        self.run = run
    }
}

/// A row of a picker: a primary line, an optional secondary line under it, trailing details, the words a search
/// matches besides the title, its kind (in a picker whose rows come in kinds), and its actions in their declared order.
public struct PickerItem: Identifiable {
    public let id: String
    public let title: String
    public var subtitle: String?
    public var systemImage: String?
    public var accessories: [PickerAccessory]
    public var keywords: [String]
    public var actions: [PickerAction]
    /// Where the row sits in a tree, for a page that shows one; nil for a flat list.
    public var tree: PickerTreePlace?
    /// When it's listed: always, only without a query, or only in a search's results.
    public var visibility: PickerVisibility
    /// Its kind, in a picker whose rows come in kinds (a project or a folder); nil elsewhere.
    public var kind: PickerRowKind?

    public init(
        id: String, title: String, subtitle: String? = nil, systemImage: String? = nil,
        accessories: [PickerAccessory] = [], keywords: [String] = [], kind: PickerRowKind? = nil,
        actions: [PickerAction], tree: PickerTreePlace? = nil, visibility: PickerVisibility = .always
    ) {
        self.kind = kind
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
public enum PickerVisibility: Equatable, Sendable {
    case always
    /// Without a query only: a tree's folders, a tree's copy of a row listed elsewhere on the page.
    case browsing
    /// In a search's results only: a row under a closed tree branch.
    case searching
}

/// A tree row's place: how deep it is, the row it's under, and whether it's a branch (open or closed) or a leaf. On a
/// branch → opens it and ← closes it; on a leaf ← selects its parent.
public struct PickerTreePlace: Equatable, Sendable {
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
public enum PickerAccessory: Hashable, Sendable {
    case text(String)
    /// A short label in a status's color.
    case badge(String, PickerTone)
    /// A keymap sequence, as keycaps.
    case keys(KeySequence)
}

/// A badge's color: the theme's roles.
public enum PickerTone: Hashable, Sendable {
    case accent, success, info, warning, danger, quiet
}

/// A titled group of rows. A nil title is an untitled group.
public struct PickerSection: Identifiable {
    public var id: String { title ?? "" }
    public let title: String?
    public let items: [PickerItem]

    public init(_ title: String?, items: [PickerItem]) {
        self.title = title
        self.items = items
    }
}

/// How a picker searches.
public enum PickerSearch {
    /// The picker ranks its own rows by the query (`FuzzyMatch` over titles and keywords).
    case local
    /// The same ranking, and the query handed over as it's typed (a host search after a pause): what the owner finds
    /// comes back as `found`, listed under the page's matches. Each row shows once: a found row the ranking already
    /// lists stays there; one the page has but the query doesn't match by characters (a pasted link) is listed with the
    /// found ones.
    case combined(found: PickerSection?, changed: @MainActor (String) -> Void)
}

/// One of a page's tabs: two or more views of the same rows (a tracker's Priority and Recent), switched in place.
public struct PickerTab: Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

/// A page's tabs: which there are, the one shown, and what switching does (its owner redraws the page).
public struct PickerTabs {
    public let tabs: [PickerTab]
    public let current: String
    public let switched: @MainActor (String) -> Void

    public init(_ tabs: [PickerTab], current: String, switched: @escaping @MainActor (String) -> Void) {
        self.tabs = tabs
        self.current = current
        self.switched = switched
    }
}

/// What a picker shows in place of rows.
public enum PickerStatus: Equatable, Sendable {
    case ready
    case loading
    /// The rows couldn't be loaded: why. Rows given anyway (a part that loaded) still show under it.
    case failed(String)
}

/// One screen of a picker: its title (the footer shows it, and where it is in the steps), the search field's
/// placeholder, its sections, how it searches, its status, and its own menu (⇧⌘K), when it has one.
public struct PickerPage {
    /// The picker context its keys resolve in (`projects`, `tracker`, …; `picker` for one without its own).
    public let context: KeymapContext
    public let title: String
    public var placeholder: String
    public var sections: [PickerSection]
    public var search: PickerSearch
    public var status: PickerStatus
    /// What the picker offers besides the rows: filters, another list, a folder browser. Nil: no menu.
    public var menu: [PickerAction]?
    /// Shown when nothing matches or there's nothing to list.
    public var empty: String
    /// Runs when the page is left by going back (Esc, or a pop to the root): an owner's state that the page stood
    /// for goes back too.
    public var left: (@MainActor () -> Void)?
    /// A tree page's branch opened (true) or closed (false) by id: its owner redraws the page.
    public var toggle: (@MainActor (String, Bool) -> Void)?
    /// Views of its rows to switch between (← → with no query), shown next to the field until a query is typed; nil:
    /// none.
    public var tabs: PickerTabs?

    public init(
        context: KeymapContext = .picker, title: String, placeholder: String = "Search…", sections: [PickerSection],
        search: PickerSearch = .local, status: PickerStatus = .ready, menu: [PickerAction]? = nil,
        empty: String = "No matches", left: (@MainActor () -> Void)? = nil,
        toggle: (@MainActor (String, Bool) -> Void)? = nil, tabs: PickerTabs? = nil
    ) {
        precondition(context.isWithin(.picker), "a picker page's context is a picker's")
        self.context = context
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

/// A picker's keys in effect for one page and selected row: what each key runs, and each action's key.
public struct PickerKeys: Sendable {
    private let byChord: [KeySequence: AppAction]
    private let byAction: [AppAction: KeySequence]

    init(_ active: [ActiveBinding]) {
        var byChord: [KeySequence: AppAction] = [:]
        var byAction: [AppAction: KeySequence] = [:]
        for binding in active {
            guard case .action(let action) = binding.binding else { continue }
            byChord[binding.sequence] = action
            if byAction[action] == nil { byAction[action] = binding.sequence }
        }
        self.byChord = byChord
        self.byAction = byAction
    }

    /// The action a single key runs.
    public func action(for chord: KeyChord) -> AppAction? { byChord[KeySequence(chord)] }

    /// The key an action runs on, when it has one: what its keycap shows.
    public func key(for action: AppAction) -> KeySequence? { byAction[action] }
}

/// The keys that order a row's actions in ⌘K and the footer, in that order: ↩, ⌘↩, ⌥↩, ⌃↩. The action bound to one
/// comes first; every other keeps its declared place.
public enum PickerSlotKey: CaseIterable, Sendable {
    case plain, command, option, control

    public var chord: KeyChord {
        switch self {
        case .plain: KeyChord(.return)
        case .command: KeyChord(.return, [.command])
        case .option: KeyChord(.return, [.option])
        case .control: KeyChord(.return, [.control])
        }
    }
}

/// A picker's state: the query, the selection, the open menu, and the stack of pages (a step pushes one; back pops
/// it). The view draws it and sends keys; every decision about what a key does is here.
@MainActor
@Observable
public final class PickerModel {
    /// What's open over the rows.
    public enum Menu: Equatable, Sendable {
        /// The selected row's actions (⌘K).
        case actions
        /// The picker's own menu (⇧⌘K).
        case picker
    }

    /// Where Esc goes, in order: an open menu closes; else a step goes back; else the picker closes.
    public enum Back: Equatable, Sendable {
        case closedMenu, steppedBack, close
    }

    public var query = "" {
        didSet { if query != oldValue { queryChanged() } }
    }
    /// The selected row's id: kept across a page's updates while it's still listed.
    public private(set) var selectedID: String?
    public private(set) var menu: Menu?
    /// Its owner is waiting on something the page doesn't show (opening a project): the picker shows it's busy, as
    /// it does while the page is loading.
    public var working = false

    /// Whether the picker shows it's busy: its owner is working, or the page is loading.
    public var busy: Bool {
        switch page.status {
        case .loading: true
        case .ready, .failed: working
        }
    }
    /// The pages, root first: the top one shows.
    public private(set) var pages: [PickerPage]
    /// Each pushed page's query and selection, restored when it's popped back to.
    private var saved: [(query: String, selected: String?)] = []

    /// The device's keymap: what each key runs here. Its owner sets it again when the host's blocks change.
    public var keymap: Keymap

    public init(_ root: PickerPage, keymap: Keymap) {
        pages = [root]
        self.keymap = keymap
        selectFirstIfNeeded()
    }

    public var page: PickerPage { pages[pages.count - 1] }

    /// The page's focus path: its keys resolve on it.
    public var path: [KeymapContext] { page.context.path }

    /// The selected row's kind, when its picker's rows come in kinds.
    public var kind: PickerRowKind? { selected?.kind }

    /// The steps so far, root first: the footer's breadcrumb.
    public var trail: [String] { pages.map(\.title) }

    /// The rows the page shows now: ranked by the query (titles and keywords) for a local search, as given otherwise.
    /// A section that matches nothing is left out.
    public var shown: [PickerSection] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        switch page.search {
        case .local where trimmed.isEmpty, .combined where trimmed.isEmpty:
            return page.sections
                .map { section in
                    PickerSection(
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
            return ranked.isEmpty ? [] : [PickerSection(nil, items: ranked)]
        case .combined(let found, _):
            // The page's rows that match, then what the owner found that they don't already show.
            let ranked = ranked(trimmed)
            let matched = Set(ranked.map(\.id))
            let more = (found?.items ?? []).filter { !matched.contains($0.id) }
            return [
                ranked.isEmpty ? nil : PickerSection(nil, items: ranked),
                more.isEmpty ? nil : PickerSection(found?.title, items: more),
            ].compactMap { $0 }
        }
    }

    /// The page's rows the query matches, best first, as one list: sections stop meaning much once the user narrows
    /// by name. A title match ranks above any keyword match (a project's name above its folder path); a row listed in
    /// two sections shows once, where it's first.
    private func ranked(_ query: String) -> [PickerItem] {
        var seen = Set<String>()
        let all = page.sections.flatMap(\.items).filter { item in
            switch item.visibility {
            case .always, .searching: seen.insert(item.id).inserted
            case .browsing: false
            }
        }
        return all.enumerated()
            .compactMap { offset, item -> (PickerItem, Int, Int)? in
                if let title = FuzzyMatch.score(query, in: item.title) { return (item, 1_000 + title, offset) }
                let keywords = item.keywords.compactMap { FuzzyMatch.score(query, in: $0) }
                return keywords.max().map { (item, $0, offset) }
            }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.2 < $1.2 }
            .map(\.0)
    }

    /// The page's tabs as shown: only without a query. A search covers every tab's rows, so they don't apply then.
    public var tabs: PickerTabs? {
        query.trimmingCharacters(in: .whitespaces).isEmpty ? page.tabs : nil
    }

    private func cycleTab(forward: Bool) -> Bool {
        guard menu == nil, let tabs, tabs.tabs.count > 1,
            let index = tabs.tabs.firstIndex(where: { $0.id == tabs.current })
        else { return false }
        let count = tabs.tabs.count
        tabs.switched(tabs.tabs[(index + (forward ? 1 : count - 1)) % count].id)
        return true
    }

    public var items: [PickerItem] { shown.flatMap(\.items) }

    public var selected: PickerItem? {
        items.first { $0.id == selectedID }
    }

    // MARK: Keys

    /// The keys in effect on the page and the selected row, resolved once: read it once per drawing, not per keycap.
    public var keys: PickerKeys { PickerKeys(keymap.active(on: path, kind: kind)) }

    /// The action `key` runs here on the selected row, when one is bound to it.
    public func boundAction(_ key: KeyChord) -> AppAction? { keys.action(for: key) }

    /// The selected row's actions as ⌘K and the footer list them: the ones bound to ↩, ⌘↩, ⌥↩, ⌃↩ first, in that
    /// order; every other in its declared place, bound or not.
    public var orderedActions: [PickerAction] {
        guard let actions = selected?.actions else { return [] }
        let keys = keys
        // An action on two slot keys is listed once, at the first.
        var first: Set<AppAction> = []
        let slotted = PickerSlotKey.allCases.compactMap { slot in
            keys.action(for: slot.chord).flatMap { bound in actions.first { $0.action == bound } }
        }
        .filter { first.insert($0.action).inserted }
        return slotted + actions.filter { !first.contains($0.action) }
    }

    /// What a click or tap on the selected row runs, for the footer: the action on ↩ when it can run (a row entry, or a
    /// move of the picker's own), else the row's first entry. Its title is the entry's, or the action's for a move.
    public var primary: (action: AppAction, title: String)? {
        if let bound = boundAction(KeyChord(.return)), canRun(bound) {
            return (bound, entry(for: bound)?.title ?? bound.title)
        }
        return selected?.actions.first.map { ($0.action, $0.title) }
    }

    /// Whether `action` can run now: the picker does it (a menu to open, a folder, a tab), or the selected row or the
    /// page's menu has it.
    public func canRun(_ action: AppAction) -> Bool {
        switch action.pickerUse {
        case .none: false
        case .move(let move): canMove(move)
        case .entry: entry(for: action) != nil
        }
    }

    /// Runs `action`; false when it can't (the row doesn't have it), and nothing happens.
    @discardableResult
    public func run(_ action: AppAction) -> Bool {
        guard canRun(action) else { return false }
        switch action.pickerUse {
        case .none: return false
        case .move(let move): return perform(move)
        case .entry:
            guard let entry = entry(for: action) else { return false }
            menu = nil
            entry.run()
            return true
        }
    }

    /// The field's submit (↩): whatever ↩ is bound to here.
    @discardableResult
    public func submit() -> Bool {
        boundAction(KeyChord(.return)).map(run) ?? false
    }

    /// A click or tap on row `id`: selects it and runs its ↩ action, else its first; with ⌘ or ⌥ held (the Mac), the
    /// action bound to ⌘↩ or ⌥↩, when it has one.
    public func click(_ id: String, modifiers: Set<Modifier> = []) {
        select(id)
        let slot: PickerSlotKey? =
            modifiers == [.command] ? .command : modifiers == [.option] ? .option : modifiers.isEmpty ? .plain : nil
        if let slot, slot != .plain {
            if let bound = boundAction(slot.chord), entry(for: bound) != nil { run(bound) }
            return
        }
        // What ↩ runs here (a move too), else the row's first.
        if let bound = boundAction(KeyChord(.return)), run(bound) { return }
        guard let first = selected?.actions.first else { return }
        menu = nil
        first.run()
    }

    /// The selected row's entry for `action`, else the page menu's.
    private func entry(for action: AppAction) -> PickerAction? {
        selected?.actions.first { $0.action == action } ?? page.menu?.first { $0.action == action }
    }

    private func canMove(_ move: PickerMove) -> Bool {
        switch move {
        case .showActions: !(selected?.actions.isEmpty ?? true)
        case .showMenu: !(page.menu?.isEmpty ?? true)
        case .openFolder: treeMove(open: true, dryRun: true)
        case .closeFolder, .selectFolder: treeMove(open: false, dryRun: true)
        case .nextTab, .previousTab: menu == nil && (tabs?.tabs.count ?? 0) > 1
        }
    }

    private func perform(_ move: PickerMove) -> Bool {
        switch move {
        case .showActions: open(.actions)
        case .showMenu: open(.picker)
        case .openFolder: treeMove(open: true, dryRun: false)
        case .closeFolder, .selectFolder: treeMove(open: false, dryRun: false)
        case .nextTab: cycleTab(forward: true)
        case .previousTab: cycleTab(forward: false)
        }
    }

    // MARK: Changes

    /// Replaces the top page, keeping the query and the selection while the selected row is still listed: a list that
    /// loaded, a host search's results.
    public func update(_ page: PickerPage) {
        pages[pages.count - 1] = page
        selectFirstIfNeeded()
    }

    /// Replaces the page at `depth` (0 is the root), when it's still open: what loaded for a page arrives after the
    /// user may have stepped elsewhere. False when that page is gone.
    @discardableResult
    public func update(_ page: PickerPage, depth: Int) -> Bool {
        guard pages.indices.contains(depth) else { return false }
        pages[depth] = page
        if depth == pages.count - 1 { selectFirstIfNeeded() }
        return true
    }

    /// Opens a step over the current page: its own query and selection; back returns to this one's.
    public func push(_ page: PickerPage) {
        saved.append((query, selectedID))
        menu = nil
        pages.append(page)
        setQuietly("")
        selectedID = nil
        selectFirstIfNeeded()
    }

    /// Esc: closes an open menu, else goes back a step, else says the picker closes.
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

    /// A tree row's move, while the query is empty (with one, the arrows are the field's caret's): opening a closed
    /// branch (`open`), closing an open one, or, on a leaf, selecting its parent. False when there's nothing to do (an
    /// open branch to open, a root leaf), so the key goes on to the field; `dryRun` only says whether there is.
    private func treeMove(open: Bool, dryRun: Bool) -> Bool {
        guard query.isEmpty, menu == nil, let item = selected, let place = item.tree, let toggle = page.toggle else {
            return false
        }
        switch (open, place.kind) {
        case (true, .branch(open: false)):
            if !dryRun { toggle(item.id, true) }
        case (false, .branch(open: true)):
            if !dryRun { toggle(item.id, false) }
        case (true, .branch(open: true)), (false, .branch(open: false)), (true, .leaf):
            return false
        case (false, .leaf):
            guard let parent = place.parent else { return false }
            if !dryRun { select(parent) }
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

    /// Opens a menu: the row's actions need a selected row with more than one, the picker's needs one. False when
    /// there's nothing to open.
    @discardableResult
    public func open(_ which: Menu) -> Bool {
        switch which {
        case .actions:
            guard let actions = selected?.actions, !actions.isEmpty else { return false }
        case .picker:
            guard let menu = page.menu, !menu.isEmpty else { return false }
        }
        menu = menu == which ? nil : which
        return true
    }

    public func closeMenu() { menu = nil }

    /// The entries of the open menu: a row's in `orderedActions` order.
    public var menuEntries: [PickerAction] {
        switch menu {
        case .actions: orderedActions
        case .picker: page.menu ?? []
        case nil: []
        }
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
