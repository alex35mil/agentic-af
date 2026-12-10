import Foundation

/// What the window's Inspector shows: one part of a session, looked into on its own, in a view that takes the whole
/// window (no sidebar, no conversation). The session stays watched under it; closing it returns to the session.
public struct SessionInspector: Sendable, Hashable, Identifiable {
    /// What it inspects, and how it shows it. A new kind (code at the session's checkout, a diff) is a new case: every
    /// view and action that handles an Inspector must handle it to compile.
    public enum Subject: Sendable, Hashable {
        /// A message's Mermaid diagram, on one of its pages.
        case diagram(MarkdownDiagram, MarkdownDiagram.Page)
    }

    /// The session it belongs to.
    public let session: SessionKey
    public private(set) var subject: Subject

    public init(session: SessionKey, subject: Subject) {
        self.session = session
        self.subject = subject
    }

    /// The same part of the session, shown the other way (a diagram's drawing or source).
    public func toggled() -> SessionInspector {
        var next = self
        switch subject {
        case .diagram(let diagram, let page): next.subject = .diagram(diagram, page.toggled)
        }
        return next
    }

    /// The same part, on `page`.
    public func showing(_ page: MarkdownDiagram.Page) -> SessionInspector {
        var next = self
        switch subject {
        case .diagram(let diagram, _): next.subject = .diagram(diagram, page)
        }
        return next
    }

    /// What a copy of it gives: a diagram's source, whichever page shows.
    public var copyText: String {
        switch subject {
        case .diagram(let diagram, _): diagram.source
        }
    }

    /// Identified by what it inspects, not how it shows it: switching pages keeps the same Inspector on screen.
    public var id: Identity { Identity(inspector: self) }

    public struct Identity: Hashable, Sendable {
        let session: SessionKey
        let diagram: String

        init(inspector: SessionInspector) {
            session = inspector.session
            switch inspector.subject {
            case .diagram(let diagram, _): self.diagram = diagram.source
            }
        }
    }

    /// Whether it still belongs to what the window shows: an Inspector is the shown session's, and showing another
    /// session (or none) closes it.
    public func belongs(to shown: SessionKey?) -> Bool { shown == session }
}
