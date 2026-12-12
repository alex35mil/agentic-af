import Foundation
import Testing

@testable import PitonKit
@testable import PitonUI

@MainActor
private func handler() -> ActionHandler {
    ActionHandler(
        store: Store(
            endpoint: .remote(url: URL(string: "ws://127.0.0.1:1")!), client: "tests", device: .mac,
            unsent: .memory))
}

private let diagram = SessionInspector.Subject.diagram(MarkdownDiagram(source: "graph TD\n A --> B"), .drawing)

/// While the Inspector is open its context is the window's path, wherever keyboard focus was left (the hidden prompt
/// box): Esc closes it, and the window's ⌘W does too.
@MainActor
@Test func theInspectorTakesTheWindowsKeys() {
    let actions = handler()
    actions.select(7)
    actions.focused = .prompt
    #expect(actions.path == KeymapContext.prompt.path)
    actions.inspect(diagram)
    #expect(actions.path == KeymapContext.inspector.path, "the box's context gives way")
    #expect(actions.press(KeyChord(.escape)) == .run(.closeInspector))
    #expect(actions.inspector == nil)
    #expect(actions.path == KeymapContext.prompt.path, "focus's context again")
    actions.inspect(diagram)
    #expect(actions.pressInInspector(KeyChord(.w, [.command]), textSelected: false))
    #expect(actions.inspector == nil)
    #expect(
        !actions.pressInInspector(KeyChord(.w, [.command]), textSelected: false),
        "with none open, \u{2318}W is the window's")
}

/// ⇥ toggles the Inspector's view; ⌘C copies what it shows (a diagram's source on either page); other keys go on.
@MainActor
@Test func theInspectorTogglesAndCopies() {
    let actions = handler()
    actions.select(7)
    actions.inspect(diagram)
    #expect(actions.press(KeyChord(.tab)) == .run(.toggleInspectorView))
    #expect(actions.inspector?.subject == .diagram(MarkdownDiagram(source: "graph TD\n A --> B"), .source))
    #expect(actions.press(KeyChord(.tab)) == .run(.toggleInspectorView))
    #expect(actions.inspector?.subject == diagram)
    // A local pasteboard: the test never replaces what the user copied.
    var copied: [String] = []
    Pasteboard.write = { copied.append($0) }
    let copies = actions.copiedInspected
    #expect(actions.pressInInspector(KeyChord(.c, [.command]), textSelected: false))
    #expect(actions.copiedInspected == copies + 1)
    #expect(copied == ["graph TD\n A --> B"])
    #expect(
        !actions.pressInInspector(KeyChord(.c, [.command]), textSelected: true),
        "a selection is the Edit menu's to copy")
    #expect(actions.copiedInspected == copies + 1)
    #expect(!actions.pressInInspector(KeyChord(.v, [.command]), textSelected: false))
}

/// The topmost picker takes its keys by what they're bound to on its page and row: ↩ and ⌘↩ run the row's entries; a
/// key bound to an action the row lacks takes the key and does nothing; → and ← go back to the field while a query
/// is typed, since their folder actions can't run then.
@MainActor
@Test func thePickerTakesItsKeys() {
    let actions = handler()
    var ran: [String] = []
    let folder = PickerItem(
        id: "apps", title: "apps", kind: .folder, actions: [PickerAction(.folderToggle) { ran.append("toggle") }],
        tree: .init(depth: 0, parent: nil, kind: .branch(open: false)))
    let project = PickerItem(
        id: "p", title: "Piton", kind: .project,
        actions: [
            PickerAction(.projectChoose) { ran.append("choose") },
            PickerAction(.projectPromptInNewWorker) { ran.append("new worker") },
        ])
    let model = PickerModel(
        PickerPage(
            context: .projects, title: "Projects", sections: [PickerSection(nil, items: [project, folder])],
            toggle: { _, _ in ran.append("opened") }),
        keymap: actions.keymap)
    let id = UUID()
    actions.modals.push(id) {}
    actions.register(picker: model, id: id, close: {})
    #expect(actions.pressInPicker(KeyChord(.return, [.command])))
    // ⌥↩ is the source's: this row has none. Taken, nothing runs.
    #expect(actions.pressInPicker(KeyChord(.return, [.option])))
    #expect(ran == ["new worker"])
    model.move(1)
    #expect(actions.pressInPicker(KeyChord(.right)))
    #expect(ran == ["new worker", "opened"])
    model.query = "a"
    #expect(!actions.pressInPicker(KeyChord(.right)), "the caret's while a query is typed")
    #expect(!actions.pressInPicker(KeyChord(.n, [.command])), "the window's")
}

/// A project row's ↩ is Choose Project, titled with where the trigger goes; the other ways to start follow, without
/// the one ↩ already is.
@MainActor
@Test func aProjectRowSaysWhereReturnGoes() {
    let store = Store(
        endpoint: .remote(url: URL(string: "ws://127.0.0.1:1")!), client: "tests", device: .mac, unsent: .memory)
    let project = ProjectEntry(path: "/p/app", name: "app")
    func rows(_ goal: NewSessionFlow.Goal) -> [(AppAction, String)] {
        let flow = NewSessionPickerModel(
            store: store, start: PickerStart(goal: goal, start: .projects(selected: nil)), open: { _ in },
            showSession: { _ in }, close: {})
        return flow.projectActions(project, choose: goal).map { ($0.action, $0.title) }
    }
    let prompt = rows(.prompt(.newWorker))
    #expect(prompt.first?.0 == .projectChoose && prompt.first?.1 == "Empty Prompt in a New Worker")
    #expect(
        prompt.map(\.0).dropFirst() == [
            .projectPromptInSource, .projectPickTrackerIssue, .projectPromptInExistingWorker,
        ])
    let tracker = rows(.tracker)
    #expect(tracker.first?.1 == "Pick Tracker Issue…")
    #expect(
        tracker.map(\.0).dropFirst() == [
            .projectPromptInNewWorker, .projectPromptInSource, .projectPromptInExistingWorker,
        ])
}

/// The "in current project" triggers need a project on screen.
@MainActor
@Test func currentProjectTriggersNeedAProject() {
    let actions = handler()
    #expect(!actions.canRun(.newSessionInCurrentProject) && !actions.canRun(.newSessionFromTrackerInCurrentProject))
    #expect(actions.shownProject == nil)
}

/// Showing another session closes the Inspector; showing the same one keeps it.
@MainActor
@Test func anotherSessionClosesTheInspector() {
    let actions = handler()
    actions.select(7)
    actions.inspect(diagram)
    actions.select(7)
    #expect(actions.inspector != nil)
    actions.select(8)
    #expect(actions.inspector == nil)
}
