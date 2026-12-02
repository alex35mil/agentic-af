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
