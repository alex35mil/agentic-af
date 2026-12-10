import Testing

@testable import PitonKit

private let diagram = MarkdownDiagram(source: "graph TD\n A --> B")

/// An Inspector belongs to the session it was opened from: showing another session, or none, leaves it.
@Test func anInspectorBelongsToItsSession() {
    let inspector = SessionInspector(session: 7, subject: .diagram(diagram, .drawing))
    #expect(inspector.belongs(to: 7))
    #expect(!inspector.belongs(to: 8))
    #expect(!inspector.belongs(to: nil))
}

/// A diagram's toggle goes to its other page and back, and stays the same Inspector; its copy is the source on either.
@Test func aDiagramInspectorTogglesItsPage() {
    let drawing = SessionInspector(session: 7, subject: .diagram(diagram, .drawing))
    let source = drawing.toggled()
    #expect(source.subject == .diagram(diagram, .source))
    #expect(source.toggled() == drawing)
    #expect(source.id == drawing.id)
    #expect(drawing.showing(.source) == source)
    #expect(drawing.copyText == diagram.source && source.copyText == diagram.source)
}
