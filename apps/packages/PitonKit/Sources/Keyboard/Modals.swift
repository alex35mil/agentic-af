import Foundation
import Observation

/// A window's open modals (the palette, sheets, confirmations, the image viewer), in the order they opened. Esc and ⌘W
/// close the topmost (`closeTop`), on every modal, so none needs its own handling; ⌘W closes the window only when none
/// is open. A modal joins where it's presented (PitonUI's `.modalDismissal(isPresented:close:)`).
@MainActor
@Observable
public final class ModalStack {
    private var entries: [(id: UUID, close: () -> Void)] = []

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }

    /// The topmost modal's id: a selector takes keys only while it's on top (no sheet or confirmation over it).
    public var topID: UUID? { entries.last?.id }

    /// Puts a modal on top (again, when it's already open).
    public func push(_ id: UUID, close: @escaping () -> Void) {
        remove(id)
        entries.append((id, close))
    }

    public func remove(_ id: UUID) {
        entries.removeAll { $0.id == id }
    }

    /// Closes the topmost modal; false when none is open.
    @discardableResult
    public func closeTop() -> Bool {
        guard let top = entries.last else { return false }
        top.close()
        return true
    }

    /// The keys that close a modal.
    public nonisolated static func closes(_ chord: KeyChord) -> Bool {
        chord == KeyChord(.escape) || chord == KeyChord(.w, [.command])
    }
}
