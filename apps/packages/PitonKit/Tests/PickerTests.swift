import Foundation
import Testing

@testable import PitonKit

@MainActor
private final class Ran {
    var actions: [String] = []
}

private let mac = Keymap(file: [], device: .mac)

private func seq(_ text: String) throws -> KeySequence { try KeySequence(parsing: text) }

/// A project row with the new-session flow's first three actions.
@MainActor
private func project(_ id: String, _ title: String, keywords: [String] = [], ran: Ran) -> PickerItem {
    PickerItem(
        id: id, title: title, keywords: keywords, kind: .project,
        actions: [AppAction.projectChoose, .projectPromptInNewWorker, .projectPromptInSource].map { action in
            PickerAction(action) { ran.actions.append("\(id).\(action.rawValue)") }
        })
}

@MainActor
private func projects(_ ran: Ran) -> PickerPage {
    PickerPage(
        context: .projects, title: "Projects",
        sections: [
            PickerSection("Favorites", items: [project("piton", "Piton", keywords: ["~/tooling/piton"], ran: ran)]),
            PickerSection(
                "Recent", items: [project("kiddo", "Kiddo", ran: ran), project("draft", "Draftist", ran: ran)]),
        ],
        menu: [PickerAction(.changeProject) { ran.actions.append("change") }])
}

@MainActor
private func worker(_ id: String, ran: Ran) -> PickerItem {
    PickerItem(
        id: id, title: id, actions: [PickerAction(.workerPromptHere) { ran.actions.append("\(id).open") }])
}

/// The first row starts selected; ↑↓ stop at the ends; a query ranks one list and selects the best match.
@MainActor @Test func selectionAndSearch() {
    let ran = Ran()
    let model = PickerModel(projects(ran), keymap: mac)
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

/// By default ↩, ⌘↩, ⌥↩ run a project row's first three actions: the keys the keymap binds, not their places.
@MainActor @Test func theKeysRunTheActionsBoundToThem() throws {
    let ran = Ran()
    let model = PickerModel(projects(ran), keymap: mac)
    #expect(model.submit())
    for key in ["command+return", "option+return"] {
        let action = try #require(model.boundAction(try seq(key).first))
        #expect(model.run(action))
    }
    #expect(
        ran.actions == ["piton.project_choose", "piton.project_prompt_in_new_worker", "piton.project_prompt_in_source"])
    // ⌃↩ is the tracker issue's: this row has none, so nothing happens.
    let tracker = try #require(model.boundAction(try seq("control+return").first))
    #expect(tracker == .projectPickTrackerIssue)
    #expect(!model.run(tracker) && ran.actions.count == 3)
}

/// A user's binding moves an action to another key; ↩ is a real binding, so the field's submit follows it.
@MainActor @Test func reboundKeysFollowTheKeymap() throws {
    let ran = Ran()
    let keymap = Keymap(
        file: [
            KeymapBlockWire(
                context: ["picker", "projects"], device: nil, overrides: false,
                bindings: [
                    ("return", .perKind(["project": .action("project_prompt_in_source")])),
                    ("command+return", .action("project_choose")),
                ])
        ], device: .mac)
    let model = PickerModel(projects(ran), keymap: keymap)
    #expect(model.submit())
    #expect(ran.actions == ["piton.project_prompt_in_source"])
    // The order follows: ↩'s action first, then ⌘↩'s, ⌥↩ (now nothing here), then the rest as declared.
    #expect(model.orderedActions.map(\.action) == [.projectPromptInSource, .projectChoose, .projectPromptInNewWorker])
    #expect(model.keys.key(for: .projectChoose) == (try seq("command+return")))
    // A click runs ↩'s action too.
    model.click("kiddo")
    #expect(ran.actions.last == "kiddo.project_prompt_in_source")
}

/// ⌘K and the footer list the actions bound to ↩, ⌘↩, ⌥↩, ⌃↩ first, in that order; everything else keeps its place,
/// bound or not.
@MainActor @Test func onlyTheSlotKeysSort() {
    let row = PickerItem(
        id: "p", title: "P", kind: .project,
        actions: [
            PickerAction(.copyAbsolutePath, group: "Copy") {},
            PickerAction(.projectPromptInExistingWorker) {},
            PickerAction(.projectPromptInSource) {},
            PickerAction(.projectChoose) {},
        ])
    let model = PickerModel(
        PickerPage(context: .projects, title: "Projects", sections: [PickerSection(nil, items: [row])]), keymap: mac)
    // ↩ Choose Project, ⌥↩ Source first; Copy and Existing Worker (⌥⌘↩, not a slot key) keep their places.
    #expect(
        model.orderedActions.map(\.action) == [
            .projectChoose, .projectPromptInSource, .copyAbsolutePath, .projectPromptInExistingWorker,
        ])
    model.open(.actions)
    #expect(model.menuEntries.map(\.action) == model.orderedActions.map(\.action))
}

/// A click runs the ↩ action, else the row's first; with ⌘ or ⌥, the ⌘↩ or ⌥↩ action when the row has one.
@MainActor @Test func clicksRunTheReturnActionOrTheFirst() {
    let ran = Ran()
    let model = PickerModel(projects(ran), keymap: mac)
    model.click("kiddo", modifiers: [.command])
    model.click("kiddo", modifiers: [.option])
    #expect(ran.actions == ["kiddo.project_prompt_in_new_worker", "kiddo.project_prompt_in_source"])
    #expect(model.selectedID == "kiddo")
    // Nothing on ↩ (off for projects): the row's first.
    let off = Keymap(
        file: [
            KeymapBlockWire(
                context: ["picker", "projects"], device: nil, overrides: false, bindings: [("return", .off)])
        ], device: .mac)
    let other = PickerModel(projects(ran), keymap: off)
    #expect(!other.submit())
    other.click("draft")
    #expect(ran.actions.last == "draft.project_choose")
}

/// A click follows ↩ when it's bound to one of the picker's own moves (opening a folder), as the field's submit does.
@MainActor @Test func aClickFollowsAMoveOnReturn() {
    var ran: [String] = []
    let folder = PickerItem(
        id: "apps", title: "apps", kind: .folder, actions: [PickerAction(.folderToggle) { ran.append("toggle") }],
        tree: .init(depth: 0, parent: nil, kind: .branch(open: false)))
    let keymap = Keymap(
        file: [
            KeymapBlockWire(
                context: ["picker", "projects"], device: nil, overrides: false,
                bindings: [("return", .perKind(["folder": .action("folder_open")]))])
        ], device: .mac)
    let model = PickerModel(
        PickerPage(
            context: .projects, title: "Projects", sections: [PickerSection(nil, items: [folder])],
            toggle: { _, open in ran.append(open ? "opened" : "closed") }),
        keymap: keymap)
    #expect(model.primary?.action == .folderOpen && model.primary?.title == "Open Folder")
    model.click("apps")
    #expect(ran == ["opened"])
}

/// Kinds of row run their own action on one key: ↩ chooses a project and opens a folder.
@MainActor @Test func oneKeyRunsEachKindsAction() {
    var ran: [String] = []
    let page = PickerPage(
        context: .projects, title: "Projects",
        sections: [
            PickerSection(
                nil,
                items: [
                    PickerItem(
                        id: "p", title: "P", kind: .project,
                        actions: [PickerAction(.projectChoose) { ran.append("choose") }]),
                    PickerItem(
                        id: "f", title: "F", kind: .folder,
                        actions: [PickerAction(.folderToggle) { ran.append("toggle") }]),
                ])
        ])
    let model = PickerModel(page, keymap: mac)
    #expect(model.submit())
    model.move(1)
    #expect(model.boundAction(KeyChord(.return)) == .folderToggle)
    #expect(model.submit())
    #expect(ran == ["choose", "toggle"])
}

/// A tracker item no worker is for starts on ↩ and edits on ⌘↩; a started one switches to its session and opens a new
/// session in its worker. A started one with no session yet: ↩ does nothing.
@MainActor @Test func trackerItemsRunTheirKindsActions() {
    var ran: [String] = []
    let items = [
        PickerItem(
            id: "12", title: "New", kind: .new,
            actions: [
                PickerAction(.itemStartSession) { ran.append("start") },
                PickerAction(.itemEditPrompt) { ran.append("edit") },
            ]),
        PickerItem(
            id: "15", title: "Started", kind: .started,
            actions: [
                PickerAction(.itemSwitchToSession) { ran.append("switch") },
                PickerAction(.itemPromptInItsWorker) { ran.append("new in worker") },
            ]),
        PickerItem(
            id: "18", title: "Empty worker", kind: .started,
            actions: [PickerAction(.itemPromptInItsWorker) { ran.append("new in 18") }]),
    ]
    let model = PickerModel(
        PickerPage(context: .tracker, title: "Tracker", sections: [PickerSection(nil, items: items)]), keymap: mac)
    for _ in items {
        model.submit()
        if let action = model.boundAction(KeyChord(.return, [.command])) { model.run(action) }
        model.move(1)
    }
    #expect(ran == ["start", "edit", "switch", "new in worker", "new in 18"])
}

/// Esc closes an open menu, else goes back a step (its query and selection restored), else closes the picker.
@MainActor @Test func escapeClosesTheMenuThenStepsBackThenCloses() {
    let ran = Ran()
    let model = PickerModel(projects(ran), keymap: mac)
    model.query = "kid"
    #expect(model.open(.actions))
    #expect(model.menu == .actions)
    #expect(model.back() == .closedMenu)
    #expect(model.menu == nil)
    model.push(
        PickerPage(context: .workers, title: "Workers", sections: [PickerSection(nil, items: [worker("w1", ran: ran)])])
    )
    #expect(model.trail == ["Projects", "Workers"])
    #expect(model.query.isEmpty && model.selectedID == "w1")
    #expect(model.path == KeymapContext.workers.path)
    #expect(model.back() == .steppedBack)
    #expect(model.query == "kid" && model.selectedID == "kiddo")
    #expect(model.back() == .close)
}

/// The picker's own menu needs one; the row's needs a selected row; opening the open one closes it.
@MainActor @Test func menusOpenOnlyWithEntries() {
    let ran = Ran()
    let model = PickerModel(projects(ran), keymap: mac)
    #expect(model.run(.pickerShowMenu))
    #expect(model.menuEntries.map(\.title) == ["Change Project…"])
    #expect(model.open(.picker))
    #expect(model.menu == nil)
    let bare = PickerModel(PickerPage(title: "Commands", sections: []), keymap: mac)
    #expect(!bare.open(.picker) && !bare.canRun(.pickerShowMenu))
    #expect(!bare.open(.actions))
}

/// The page menu's entry runs on its key wherever the row lacks it (Change Project on ⌘O).
@MainActor @Test func aPageMenusEntryRunsOnItsKey() throws {
    let ran = Ran()
    let model = PickerModel(projects(ran), keymap: mac)
    let action = try #require(model.boundAction(try seq("command+o").first))
    #expect(model.run(action) && ran.actions == ["change"])
    #expect(!model.run(.commandPalette), "not a picker's")
}

/// A combined search filters the page's rows at once and hands the query over; what the owner finds beyond them is
/// listed under them, each row once. A restored step's query isn't searched again.
@MainActor @Test func combinedSearchFiltersAndAddsWhatsFound() {
    let ran = Ran()
    var searched: [String] = []
    func page(found: [PickerItem]) -> PickerPage {
        PickerPage(
            context: .workers, title: "Workers",
            sections: [PickerSection("Priority", items: [worker("Fix login", ran: ran), worker("Zebra", ran: ran)])],
            search: .combined(found: PickerSection("More", items: found)) { searched.append($0) })
    }
    let model = PickerModel(projects(ran), keymap: mac)
    model.push(page(found: []))
    model.query = "log"
    #expect(searched == ["log"])
    #expect(model.items.map(\.id) == ["Fix login"], "filtered at once")
    // The host found the same row again (matched already: once), a new one, and one listed but not matched by
    // characters (a pasted link), under the page's matches.
    model.update(page(found: [worker("Fix login", ran: ran), worker("Logout", ran: ran), worker("Zebra", ran: ran)]))
    #expect(model.shown.map(\.title) == [nil, "More"])
    #expect(model.items.map(\.id) == ["Fix login", "Logout", "Zebra"])
    _ = model.back()
    #expect(searched == ["log"], "going back doesn't search")
}

/// → and ← (the tabs' actions by default) cycle a page's tabs with no query, wrapping both ways; with a query the tabs
/// are hidden and the actions can't run, so the keys go back to the field's caret.
@MainActor @Test func tabsCycleBothWays() {
    var current = "priority"
    func page() -> PickerPage {
        PickerPage(
            context: .tracker, title: "Issues", sections: [],
            tabs: PickerTabs(
                [PickerTab(id: "priority", title: "Priority"), PickerTab(id: "recent", title: "Recent")],
                current: current, switched: { current = $0 }))
    }
    let model = PickerModel(page(), keymap: mac)
    #expect(model.boundAction(KeyChord(.right)) == .trackerNextTab)
    #expect(model.run(.trackerNextTab) && current == "recent")
    model.update(page())
    #expect(model.run(.trackerNextTab) && current == "priority", "wraps")
    model.update(page())
    #expect(model.run(.trackerPreviousTab) && current == "recent", "← goes back, wrapping")
    model.update(page())
    model.query = "fix"
    #expect(model.tabs == nil, "a search covers both: no tabs")
    #expect(!model.canRun(.trackerNextTab) && !model.run(.trackerNextTab) && current == "recent", "the caret's")
    #expect(AppAction.trackerNextTab.passesThroughWhenUnavailable)
    model.query = ""
    #expect(model.tabs?.current == "recent", "back as they were")
}

/// An update keeps the selection while the selected row is still listed.
@MainActor @Test func updatesKeepTheSelection() {
    let ran = Ran()
    let model = PickerModel(projects(ran), keymap: mac)
    model.select("kiddo")
    var page = projects(ran)
    page.sections.append(PickerSection("More", items: [project("x", "X", ran: ran)]))
    model.update(page)
    #expect(model.selectedID == "kiddo")
    model.update(
        PickerPage(
            context: .projects, title: "Projects", sections: [PickerSection(nil, items: [project("x", "X", ran: ran)])])
    )
    #expect(model.selectedID == "x")
}

/// Every picker's defaults resolve on its path and for its kinds, on every device, with nothing refused or shadowed.
@Test func eachPickersDefaultsResolve() throws {
    let expected: [(KeymapContext, PickerRowKind?, String, AppAction)] = [
        (.picker, nil, "return", .sessionShow),
        (.picker, nil, "command+k", .pickerShowActions),
        (.picker, nil, "shift+command+k", .pickerShowMenu),
        (.picker, nil, "command+o", .changeProject),
        (.projects, .project, "return", .projectChoose),
        (.projects, .project, "command+return", .projectPromptInNewWorker),
        (.projects, .project, "option+return", .projectPromptInSource),
        (.projects, .project, "control+return", .projectPickTrackerIssue),
        (.projects, .project, "option+command+return", .projectPromptInExistingWorker),
        (.projects, .project, "left", .projectSelectParentFolder),
        (.projects, .folder, "return", .folderToggle),
        (.projects, .folder, "right", .folderOpen),
        (.projects, .folder, "left", .folderClose),
        (.projects, .folder, "command+k", .pickerShowActions),
        (.tracker, .new, "return", .itemStartSession),
        (.tracker, .new, "command+return", .itemEditPrompt),
        (.tracker, .started, "return", .itemSwitchToSession),
        (.tracker, .started, "command+return", .itemPromptInItsWorker),
        (.tracker, .new, "right", .trackerNextTab),
        (.tracker, .started, "left", .trackerPreviousTab),
        (.workers, nil, "return", .workerPromptHere),
        (.commandPalette, nil, "return", .paletteRunCommand),
    ]
    for device in ClientDevice.allCases {
        let keymap = Keymap(file: [], device: device)
        for (context, kind, key, action) in expected {
            #expect(
                keymap.resolve(try seq(key), on: context.path, kind: kind) == .action(action),
                "\(key) in \(context) on \(kind.map(\.rawValue) ?? "-") on \(device)")
        }
        for context in [KeymapContext.picker, .projects, .tracker, .workers, .commandPalette] {
            let issues = keymap.resolved(on: context.path).filter { $0.binding.context == context }.flatMap(\.issues)
            #expect(issues.isEmpty, "\(issues) in \(context) on \(device)")
        }
    }
}

/// Leaving a step runs its `left`; going back to the root leaves every step, top first, and selects the given row.
@MainActor @Test func leavingStepsRunsTheirLeftAndPopsToTheRoot() {
    let ran = Ran()
    let model = PickerModel(projects(ran), keymap: mac)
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
    let model = PickerModel(projects(ran), keymap: mac)
    model.push(PickerPage(context: .workers, title: "Workers", sections: [], status: .loading))
    #expect(
        model.update(
            PickerPage(
                context: .workers, title: "Workers", sections: [PickerSection(nil, items: [worker("f", ran: ran)])]),
            depth: 1))
    #expect(model.selectedID == "f")
    _ = model.back()
    #expect(!model.update(PickerPage(title: "Workers", sections: []), depth: 1))
}

/// A name match ranks above a path match; rows only for browsing (a tree's folders, a tree's copy of a project listed
/// above) leave a search, and rows only for searching (a project under a closed folder) join it.
@MainActor @Test func visibilityAndNameFirst() {
    let ran = Ran()
    let page = PickerPage(
        context: .projects, title: "Projects",
        sections: [
            PickerSection("Recent", items: [project("tooling", "Tooling", ran: ran)]),
            PickerSection(
                "On Disk",
                items: [
                    PickerItem(id: "f", title: "drafts", kind: .folder, actions: [], visibility: .browsing),
                    PickerItem(
                        id: "p", title: "Piton", keywords: ["Projects/tooling/Piton"], kind: .project, actions: [],
                        visibility: .searching),
                    PickerItem(id: "t2", title: "Tooling", kind: .project, actions: [], visibility: .browsing),
                ]),
        ])
    let model = PickerModel(page, keymap: mac)
    #expect(model.items.map(\.id) == ["tooling", "f", "t2"])
    model.query = "too"
    #expect(model.items.map(\.id) == ["tooling", "p"], "the name match first, then the path match")
    model.query = "dra"
    #expect(model.items.isEmpty, "folders aren't search results")
}

/// → opens a closed folder and ← closes an open one; ← on a project in the tree selects its folder. Where there's
/// nothing to do (an open folder's →, a query typed), they can't run, so the key goes on to the field.
@MainActor @Test func folderKeys() {
    var toggled: [(String, Bool)] = []
    func page(open: Bool) -> PickerPage {
        var items = [
            PickerItem(
                id: "apps", title: "apps", kind: .folder, actions: [PickerAction(.folderToggle) {}],
                tree: .init(depth: 0, parent: nil, kind: .branch(open: open)))
        ]
        if open {
            items.append(
                PickerItem(
                    id: "kiddo", title: "Kiddo", kind: .project, actions: [],
                    tree: .init(depth: 1, parent: "apps", kind: .leaf)))
        }
        return PickerPage(
            context: .projects, title: "Projects", sections: [PickerSection(nil, items: items)],
            toggle: { id, open in toggled.append((id, open)) })
    }
    let model = PickerModel(page(open: false), keymap: mac)
    #expect(model.boundAction(KeyChord(.left)) == .folderClose)
    #expect(!model.canRun(.folderClose), "← on a closed folder: nothing to do, the caret's")
    #expect(model.run(.folderOpen))
    #expect(toggled.last! == ("apps", true))
    model.update(page(open: true))
    #expect(!model.canRun(.folderOpen) && toggled.count == 1, "→ on an open one: nothing to do")
    model.move(1)
    #expect(model.boundAction(KeyChord(.left)) == .projectSelectParentFolder)
    #expect(model.run(.projectSelectParentFolder) && model.selectedID == "apps", "← on a project selects its folder")
    #expect(model.run(.folderClose))
    #expect(toggled.last! == ("apps", false))
    model.query = "a"
    #expect(!model.canRun(.folderOpen) && !model.canRun(.folderClose), "with a query the arrows are the field's")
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
