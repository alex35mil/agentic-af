import Foundation
import Testing

@testable import PitonKit

@MainActor
private final class Ran {
    var actions: [String] = []
}

@MainActor
private func item(_ id: String, _ title: String, keywords: [String] = [], ran: Ran) -> PickerItem {
    PickerItem(
        id: id, title: title, keywords: keywords,
        actions: ["open", "second", "third"].map { name in
            PickerAction(name) { ran.actions.append("\(id).\(name)") }
        })
}

@MainActor
private func projects(_ ran: Ran) -> PickerPage {
    PickerPage(
        title: "Projects",
        sections: [
            PickerSection("Favorites", items: [item("piton", "Piton", keywords: ["~/tooling/piton"], ran: ran)]),
            PickerSection("Recent", items: [item("kiddo", "Kiddo", ran: ran), item("draft", "Draftist", ran: ran)]),
        ],
        menu: [PickerAction("Choose a Folder…") { ran.actions.append("folder") }])
}

/// The first row starts selected; ↑↓ stop at the ends; a query ranks one list and selects the best match.
@MainActor @Test func selectionAndSearch() {
    let ran = Ran()
    let model = PickerModel(projects(ran))
    #expect(model.selectedID == "piton")
    model.move(-1)
    #expect(model.selectedID == "piton")
    model.move(5)
    #expect(model.selectedID == "draft")
    model.query = "dra"
    #expect(model.shown.count == 1 && model.items.map(\.id) == ["draft"])
    #expect(model.selectedID == "draft")
    // Keywords match too.
    model.query = "tooling"
    #expect(model.items.map(\.id) == ["piton"])
    model.query = "zzz"
    #expect(model.items.isEmpty && model.selected == nil)
}

/// ↩, ⌘↩, ⌥↩ run a row's first three actions; a row with fewer runs nothing for the rest.
@MainActor @Test func slotsRunTheRowsActions() {
    let ran = Ran()
    let model = PickerModel(projects(ran))
    #expect(model.run(.primary) && model.run(.secondary) && model.run(.tertiary))
    #expect(ran.actions == ["piton.open", "piton.second", "piton.third"])
    let single = PickerModel(
        PickerPage(
            title: "Commands",
            sections: [
                PickerSection(nil, items: [PickerItem(id: "a", title: "A", actions: [PickerAction("Run") {}])])
            ]))
    #expect(single.run(.primary))
    #expect(!single.run(.secondary))
}

/// Esc closes an open menu, else goes back a step (its query and selection restored), else closes the picker.
@MainActor @Test func escapeClosesTheMenuThenStepsBackThenCloses() {
    let ran = Ran()
    let model = PickerModel(projects(ran))
    model.query = "kid"
    #expect(model.open(.actions))
    #expect(model.menu == .actions)
    #expect(model.back() == .closedMenu)
    #expect(model.menu == nil)
    model.push(PickerPage(title: "Issues", sections: [PickerSection(nil, items: [item("i1", "Fix it", ran: ran)])]))
    #expect(model.trail == ["Projects", "Issues"])
    #expect(model.query.isEmpty && model.selectedID == "i1")
    #expect(model.back() == .steppedBack)
    #expect(model.query == "kid" && model.selectedID == "kiddo")
    #expect(model.back() == .close)
}

/// The picker's own menu needs one; the row's needs a selected row; opening the open one closes it.
@MainActor @Test func menusOpenOnlyWithEntries() {
    let ran = Ran()
    let model = PickerModel(projects(ran))
    #expect(model.open(.picker))
    #expect(model.menuEntries.map(\.title) == ["Choose a Folder…"])
    #expect(model.open(.picker))
    #expect(model.menu == nil)
    let bare = PickerModel(PickerPage(title: "Commands", sections: []))
    #expect(!bare.open(.picker))
    #expect(!bare.open(.actions))
}

/// A combined search filters the page's rows at once and hands the query over; what the owner finds beyond them is
/// listed under them, each row once. A restored step's query isn't searched again.
@MainActor @Test func combinedSearchFiltersAndAddsWhatsFound() {
    let ran = Ran()
    var searched: [String] = []
    func page(found: [PickerItem]) -> PickerPage {
        PickerPage(
            title: "Issues",
            sections: [
                PickerSection("Priority", items: [item("i1", "Fix login", ran: ran), item("i2", "Zebra", ran: ran)])
            ],
            search: .combined(found: PickerSection("More", items: found)) { searched.append($0) })
    }
    let model = PickerModel(projects(ran))
    model.push(page(found: []))
    model.query = "log"
    #expect(searched == ["log"])
    #expect(model.items.map(\.id) == ["i1"], "filtered at once")
    // The host found i1 again (matched already: once), i3 (new), and i2 (listed, but not matched by characters: a
    // pasted link), under the page's matches.
    model.update(
        page(found: [
            item("i1", "Fix login", ran: ran), item("i3", "Logout", ran: ran), item("i2", "Zebra", ran: ran),
        ]))
    #expect(model.shown.map(\.title) == [nil, "More"])
    #expect(model.items.map(\.id) == ["i1", "i3", "i2"])
    _ = model.back()
    #expect(searched == ["log"], "going back doesn't search")
}

/// → and ← with no query cycle a page's tabs, wrapping both ways; with a query the tabs are hidden and the keys are the
/// caret's; a page without tabs leaves them alone.
@MainActor @Test func tabsCycleBothWays() {
    var current = "priority"
    func page() -> PickerPage {
        PickerPage(
            title: "Issues", sections: [],
            tabs: PickerTabs(
                [PickerTab(id: "priority", title: "Priority"), PickerTab(id: "recent", title: "Recent")],
                current: current, switched: { current = $0 }))
    }
    let model = PickerModel(page())
    #expect(model.horizontal(forward: true) && current == "recent")
    model.update(page())
    #expect(model.horizontal(forward: true) && current == "priority", "wraps")
    model.update(page())
    #expect(model.horizontal(forward: false) && current == "recent", "← goes back, wrapping")
    model.update(page())
    model.query = "fix"
    #expect(model.tabs == nil, "a search covers both: no tabs")
    #expect(!model.horizontal(forward: true) && current == "recent", "the caret's")
    model.query = ""
    #expect(model.tabs?.current == "recent", "back as they were")
    #expect(!PickerModel(PickerPage(title: "X", sections: [])).horizontal(forward: true))
}

/// An update keeps the selection while the selected row is still listed.
@MainActor @Test func updatesKeepTheSelection() {
    let ran = Ran()
    let model = PickerModel(projects(ran))
    model.select("kiddo")
    var page = projects(ran)
    page.sections.append(PickerSection("More", items: [item("x", "X", ran: ran)]))
    model.update(page)
    #expect(model.selectedID == "kiddo")
    model.update(PickerPage(title: "Projects", sections: [PickerSection(nil, items: [item("x", "X", ran: ran)])]))
    #expect(model.selectedID == "x")
}

/// Every picker's keys resolve on its path, on every device, with nothing refused or shadowed: ⌘↩, ⌥↩, ⌘K, ⇧⌘K.
/// ↩ is the search field's own (a plain key in a field), so it isn't a binding.
@Test func thePickerKeysResolveOnItsPath() throws {
    let path = KeymapContext.picker.path
    for device in ClientDevice.allCases {
        let keymap = Keymap(file: [], device: device)
        for (key, action) in [
            ("command+return", AppAction.pickerSecondary), ("option+return", .pickerTertiary),
            ("command+k", .pickerActions), ("shift+command+k", .pickerMenu),
        ] {
            #expect(try keymap.resolve(KeySequence(parsing: key), on: path) == .action(action), "\(key) on \(device)")
        }
        let issues = keymap.resolved(on: path).filter { $0.binding.context == .picker }.flatMap(\.issues)
        #expect(issues.isEmpty, "\(issues) on \(device)")
    }
}

/// Leaving a step runs its `left`; going back to the root leaves every step, top first, and selects the given row.
@MainActor @Test func leavingStepsRunsTheirLeftAndPopsToTheRoot() {
    let ran = Ran()
    let model = PickerModel(projects(ran))
    var left: [String] = []
    model.push(PickerPage(title: "Folders", sections: [], left: { left.append("folders") }))
    model.push(PickerPage(title: "Sub", sections: [], left: { left.append("sub") }))
    #expect(model.back() == .steppedBack)
    #expect(left == ["sub"])
    model.push(PickerPage(title: "Sub", sections: [], left: { left.append("sub") }))
    model.popToRoot(selecting: "kiddo")
    #expect(left == ["sub", "sub", "folders"])
    #expect(model.pages.count == 1 && model.selectedID == "kiddo")
}

/// What loads for a page arrives by depth: it lands while that page is open, and is dropped once it's gone.
@MainActor @Test func updatesByDepth() {
    let ran = Ran()
    let model = PickerModel(projects(ran))
    model.push(PickerPage(title: "Folders", sections: [], status: .loading))
    #expect(
        model.update(
            PickerPage(title: "Folders", sections: [PickerSection(nil, items: [item("f", "F", ran: ran)])]),
            depth: 1))
    #expect(model.selectedID == "f")
    _ = model.back()
    #expect(!model.update(PickerPage(title: "Folders", sections: []), depth: 1))
}

/// A row's action with its own keymap action runs on that action, only where the selected row has it.
@MainActor @Test func aRowsOwnKeymapAction() {
    var ran: [String] = []
    let row = PickerItem(
        id: "p", title: "P",
        actions: [
            PickerAction("Continue") { ran.append("continue") },
            PickerAction("Existing Worker", keymapAction: .newSessionExistingWorker) { ran.append("worker") },
        ])
    let model = PickerModel(PickerPage(title: "Projects", sections: [PickerSection(nil, items: [row])]))
    #expect(model.run(.newSessionExistingWorker))
    #expect(ran == ["worker"])
    #expect(!model.run(.commandPalette))
}

/// A name match ranks above a path match; rows only for browsing (a tree's folders, a tree's copy of a project listed
/// above) leave a search, and rows only for searching (a project under a closed folder) join it.
@MainActor @Test func visibilityAndNameFirst() {
    let ran = Ran()
    let page = PickerPage(
        title: "Projects",
        sections: [
            PickerSection("Recent", items: [item("tooling", "Tooling", ran: ran)]),
            PickerSection(
                "On Disk",
                items: [
                    PickerItem(id: "f", title: "drafts", actions: [], visibility: .browsing),
                    PickerItem(
                        id: "p", title: "Piton", keywords: ["Projects/tooling/Piton"], actions: [],
                        visibility: .searching),
                    PickerItem(id: "t2", title: "Tooling", actions: [], visibility: .browsing),
                ]),
        ])
    let model = PickerModel(page)
    #expect(model.items.map(\.id) == ["tooling", "f", "t2"])
    model.query = "too"
    #expect(model.items.map(\.id) == ["tooling", "p"], "the name match first, then the path match")
    model.query = "dra"
    #expect(model.items.isEmpty, "folders aren't search results")
}

/// On a branch → opens and ← closes it (taking the key even when it's already so); on a leaf ← selects the parent.
/// Not while a query is typed (the arrows move the caret then).
@MainActor @Test func treeKeys() {
    var toggled: [(String, Bool)] = []
    func page(open: Bool) -> PickerPage {
        var items = [
            PickerItem(
                id: "apps", title: "apps", actions: [], tree: .init(depth: 0, parent: nil, kind: .branch(open: open)))
        ]
        if open {
            items.append(
                PickerItem(
                    id: "kiddo", title: "Kiddo", actions: [], tree: .init(depth: 1, parent: "apps", kind: .leaf)))
        }
        return PickerPage(
            title: "Projects", sections: [PickerSection(nil, items: items)],
            toggle: { id, open in toggled.append((id, open)) })
    }
    let model = PickerModel(page(open: false))
    #expect(model.toggle(open: false) && toggled.isEmpty, "← on a closed branch: nothing, the key still taken")
    #expect(model.toggle(open: true))
    #expect(toggled.last! == ("apps", true))
    model.update(page(open: true))
    #expect(model.toggle(open: true) && model.selectedID == "apps" && toggled.count == 1, "→ on an open one: nothing")
    model.move(1)
    #expect(model.toggle(open: false) && model.selectedID == "apps", "← on a leaf selects its parent")
    #expect(model.toggle(open: false))
    #expect(toggled.last! == ("apps", false))
    model.query = "k"
    #expect(!model.toggle(open: true), "with a query the arrows are the field's")
}

/// The best match's characters, for highlighting: the same match the score ranked by (word starts preferred).
@Test func matchedCharactersAreTheBestMatch() {
    let path = "Projects/personal/tooling/Piton"
    let found = FuzzyMatch.matched("tool", in: path) ?? []
    #expect(String(found.map { path[$0] }) == "tool")
    #expect(
        path.distance(from: path.startIndex, to: found[0]) == 18, "the word start, not an earlier scattered t-o-o-l")
    #expect(FuzzyMatch.matched("zz", in: path) == nil)
    #expect(FuzzyMatch.matched("", in: path) == [])
}

/// Grouped actions (Copy) are in ⌘K only: they never fill ↩, ⌘↩, or ⌥↩, even on a row with one plain action.
@MainActor @Test func groupedActionsDontFillSlots() {
    var ran: [String] = []
    let row = PickerItem(
        id: "f", title: "sandbox",
        actions: [
            PickerAction("Open") { ran.append("open") },
            PickerAction("Copy Absolute Path", group: "Copy") { ran.append("copy") },
        ])
    let model = PickerModel(PickerPage(title: "Projects", sections: [PickerSection(nil, items: [row])]))
    #expect(model.action(.primary)?.title == "Open")
    #expect(model.action(.secondary) == nil)
    #expect(!model.run(.secondary) && ran.isEmpty)
}
