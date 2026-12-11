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
