import Foundation
import Testing

@testable import PitonKit

@MainActor
private final class Ran {
    var actions: [String] = []
}

@MainActor
private func item(_ id: String, _ title: String, keywords: [String] = [], ran: Ran) -> SelectorItem {
    SelectorItem(
        id: id, title: title, keywords: keywords,
        actions: ["open", "second", "third"].map { name in
            SelectorAction(name) { ran.actions.append("\(id).\(name)") }
        })
}

@MainActor
private func projects(_ ran: Ran) -> SelectorPage {
    SelectorPage(
        title: "Projects",
        sections: [
            SelectorSection("Favorites", items: [item("piton", "Piton", keywords: ["~/tooling/piton"], ran: ran)]),
            SelectorSection("Recent", items: [item("kiddo", "Kiddo", ran: ran), item("draft", "Draftist", ran: ran)]),
        ],
        menu: [SelectorAction("Choose a Folder…") { ran.actions.append("folder") }])
}

/// The first row starts selected; ↑↓ stop at the ends; a query ranks one list and selects the best match.
@MainActor @Test func selectionAndSearch() {
    let ran = Ran()
    let model = SelectorModel(projects(ran))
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
    let model = SelectorModel(projects(ran))
    #expect(model.run(.primary) && model.run(.secondary) && model.run(.tertiary))
    #expect(ran.actions == ["piton.open", "piton.second", "piton.third"])
    let single = SelectorModel(
        SelectorPage(
            title: "Commands",
            sections: [
                SelectorSection(nil, items: [SelectorItem(id: "a", title: "A", actions: [SelectorAction("Run") {}])])
            ]))
    #expect(single.run(.primary))
    #expect(!single.run(.secondary))
}

/// Esc closes an open menu, else goes back a step (its query and selection restored), else closes the selector.
@MainActor @Test func escapeClosesTheMenuThenStepsBackThenCloses() {
    let ran = Ran()
    let model = SelectorModel(projects(ran))
    model.query = "kid"
    #expect(model.open(.actions))
    #expect(model.menu == .actions)
    #expect(model.back() == .closedMenu)
    #expect(model.menu == nil)
    model.push(SelectorPage(title: "Issues", sections: [SelectorSection(nil, items: [item("i1", "Fix it", ran: ran)])]))
    #expect(model.trail == ["Projects", "Issues"])
    #expect(model.query.isEmpty && model.selectedID == "i1")
    #expect(model.back() == .steppedBack)
    #expect(model.query == "kid" && model.selectedID == "kiddo")
    #expect(model.back() == .close)
}

/// The selector's own menu needs one; the row's needs a selected row; opening the open one closes it.
@MainActor @Test func menusOpenOnlyWithEntries() {
    let ran = Ran()
    let model = SelectorModel(projects(ran))
    #expect(model.open(.selector))
    #expect(model.menuEntries.map(\.title) == ["Choose a Folder…"])
    #expect(model.open(.selector))
    #expect(model.menu == nil)
    let bare = SelectorModel(SelectorPage(title: "Commands", sections: []))
    #expect(!bare.open(.selector))
    #expect(!bare.open(.actions))
}

/// A remote search hands the query over as it's typed and shows its rows as given; a restored step's query isn't
/// searched again.
@MainActor @Test func remoteSearchHandsTheQueryOver() {
    let ran = Ran()
    var searched: [String] = []
    let page = SelectorPage(
        title: "Issues", sections: [SelectorSection(nil, items: [item("i1", "Zebra", ran: ran)])],
        search: .remote { searched.append($0) })
    let model = SelectorModel(projects(ran))
    model.push(page)
    model.query = "q"
    #expect(searched == ["q"])
    #expect(model.items.map(\.id) == ["i1"], "rows as given, not ranked by the query")
    model.update(SelectorPage(title: "Issues", sections: [], search: page.search, status: .loading))
    #expect(model.items.isEmpty && model.page.status == .loading)
}

/// An update keeps the selection while the selected row is still listed.
@MainActor @Test func updatesKeepTheSelection() {
    let ran = Ran()
    let model = SelectorModel(projects(ran))
    model.select("kiddo")
    var page = projects(ran)
    page.sections.append(SelectorSection("More", items: [item("x", "X", ran: ran)]))
    model.update(page)
    #expect(model.selectedID == "kiddo")
    model.update(SelectorPage(title: "Projects", sections: [SelectorSection(nil, items: [item("x", "X", ran: ran)])]))
    #expect(model.selectedID == "x")
}

/// Every selector's keys resolve on its path, on every device, with nothing refused or shadowed: ⌘↩, ⌥↩, ⌘K, ⇧⌘K.
/// ↩ is the search field's own (a plain key in a field), so it isn't a binding.
@Test func theSelectorKeysResolveOnItsPath() throws {
    let path = KeymapContext.selector.path
    for device in ClientDevice.allCases {
        let keymap = Keymap(file: [], device: device)
        for (key, action) in [
            ("command+return", AppAction.selectorSecondary), ("option+return", .selectorTertiary),
            ("command+k", .selectorActions), ("shift+command+k", .selectorMenu),
        ] {
            #expect(try keymap.resolve(KeySequence(parsing: key), on: path) == .action(action), "\(key) on \(device)")
        }
        let issues = keymap.resolved(on: path).filter { $0.binding.context == .selector }.flatMap(\.issues)
        #expect(issues.isEmpty, "\(issues) on \(device)")
    }
}

/// Leaving a step runs its `left`; going back to the root leaves every step, top first, and selects the given row.
@MainActor @Test func leavingStepsRunsTheirLeftAndPopsToTheRoot() {
    let ran = Ran()
    let model = SelectorModel(projects(ran))
    var left: [String] = []
    model.push(SelectorPage(title: "Folders", sections: [], left: { left.append("folders") }))
    model.push(SelectorPage(title: "Sub", sections: [], left: { left.append("sub") }))
    #expect(model.back() == .steppedBack)
    #expect(left == ["sub"])
    model.push(SelectorPage(title: "Sub", sections: [], left: { left.append("sub") }))
    model.popToRoot(selecting: "kiddo")
    #expect(left == ["sub", "sub", "folders"])
    #expect(model.pages.count == 1 && model.selectedID == "kiddo")
}

/// What loads for a page arrives by depth: it lands while that page is open, and is dropped once it's gone.
@MainActor @Test func updatesByDepth() {
    let ran = Ran()
    let model = SelectorModel(projects(ran))
    model.push(SelectorPage(title: "Folders", sections: [], status: .loading))
    #expect(
        model.update(
            SelectorPage(title: "Folders", sections: [SelectorSection(nil, items: [item("f", "F", ran: ran)])]),
            depth: 1))
    #expect(model.selectedID == "f")
    _ = model.back()
    #expect(!model.update(SelectorPage(title: "Folders", sections: []), depth: 1))
}

/// A row's action with its own keymap action runs on that action, only where the selected row has it.
@MainActor @Test func aRowsOwnKeymapAction() {
    var ran: [String] = []
    let row = SelectorItem(
        id: "p", title: "P",
        actions: [
            SelectorAction("Continue") { ran.append("continue") },
            SelectorAction("Existing Worker", keymapAction: .newSessionExistingWorker) { ran.append("worker") },
        ])
    let model = SelectorModel(SelectorPage(title: "Projects", sections: [SelectorSection(nil, items: [row])]))
    #expect(model.run(.newSessionExistingWorker))
    #expect(ran == ["worker"])
    #expect(!model.run(.commandPalette))
}

/// A name match ranks above a path match; rows only for browsing (a tree's folders, a tree's copy of a project listed
/// above) leave a search, and rows only for searching (a project under a closed folder) join it.
@MainActor @Test func visibilityAndNameFirst() {
    let ran = Ran()
    let page = SelectorPage(
        title: "Projects",
        sections: [
            SelectorSection("Recent", items: [item("tooling", "Tooling", ran: ran)]),
            SelectorSection(
                "On Disk",
                items: [
                    SelectorItem(id: "f", title: "drafts", actions: [], visibility: .browsing),
                    SelectorItem(
                        id: "p", title: "Piton", keywords: ["Projects/tooling/Piton"], actions: [],
                        visibility: .searching),
                    SelectorItem(id: "t2", title: "Tooling", actions: [], visibility: .browsing),
                ]),
        ])
    let model = SelectorModel(page)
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
    func page(open: Bool) -> SelectorPage {
        var items = [
            SelectorItem(
                id: "apps", title: "apps", actions: [], tree: .init(depth: 0, parent: nil, kind: .branch(open: open)))
        ]
        if open {
            items.append(
                SelectorItem(
                    id: "kiddo", title: "Kiddo", actions: [], tree: .init(depth: 1, parent: "apps", kind: .leaf)))
        }
        return SelectorPage(
            title: "Projects", sections: [SelectorSection(nil, items: items)],
            toggle: { id, open in toggled.append((id, open)) })
    }
    let model = SelectorModel(page(open: false))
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
    let row = SelectorItem(
        id: "f", title: "sandbox",
        actions: [
            SelectorAction("Open") { ran.append("open") },
            SelectorAction("Copy Absolute Path", group: "Copy") { ran.append("copy") },
        ])
    let model = SelectorModel(SelectorPage(title: "Projects", sections: [SelectorSection(nil, items: [row])]))
    #expect(model.action(.primary)?.title == "Open")
    #expect(model.action(.secondary) == nil)
    #expect(!model.run(.secondary) && ran.isEmpty)
}
