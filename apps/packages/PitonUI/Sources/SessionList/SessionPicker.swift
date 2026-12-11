import PitonKit
import SwiftUI

/// The session picker (⌘T): a picker over the live sessions and the drafts (`Store.switchable`): needing input first,
/// then drafts, then working, then idle, the latest activity first within each. A row is the session's title (a
/// draft's first line) over its project and, when it's for one, its tracker item's reference (`app · #12`), with its
/// status on the right in the status's color; a search matches the title, then the project, the checkout, and the
/// reference. ↩ shows the session or opens the draft. The list is taken as the picker opens, so rows don't move under
/// the user while they choose.
struct SessionPicker: View {
    let handler: ActionHandler
    @State private var model: PickerModel

    init(handler: ActionHandler) {
        self.handler = handler
        _model = State(initialValue: PickerModel(Self.page(handler: handler), keymap: handler.keymap))
    }

    var body: some View {
        PickerOverlay(model: model) { handler.switchingSession = false }
    }

    @MainActor
    private static func page(handler: ActionHandler) -> PickerPage {
        let items = handler.store.switchable.map { row in item(row, handler: handler) }
        return PickerPage(
            title: "Sessions", placeholder: "Search sessions", sections: [PickerSection(nil, items: items)],
            empty: "No running sessions or drafts")
    }

    @MainActor
    private static func item(_ row: Switchable, handler: ActionHandler) -> PickerItem {
        let project = URL(fileURLWithPath: row.project).lastPathComponent
        switch row {
        case .session(let session, let live):
            let reference = session.item?.reference
            return PickerItem(
                id: row.id, title: session.displayTitle, subtitle: subtitle(project, reference),
                accessories: [.badge(live.status.label, tone(live.status))],
                keywords: [project, session.checkout.label] + [reference].compactMap { $0 },
                actions: [
                    PickerAction(.sessionOpen, title: "Show", systemImage: "arrow.right") { [weak handler] in
                        handler?.switchingSession = false
                        handler?.select(session.key)
                    }
                ])
        case .draft(let draft, _):
            let prompt = NewPrompt(draft: draft)
            let reference = prompt?.session.item?.reference
            return PickerItem(
                id: row.id, title: draft.text.split(separator: "\n").first.map(String.init) ?? "New session",
                subtitle: subtitle(project, reference), accessories: [.badge("Draft", .quiet)],
                keywords: [project] + [prompt?.session.checkout.label, reference].compactMap { $0 },
                actions: [
                    PickerAction(.sessionOpen, title: "Open", systemImage: "arrow.right") { [weak handler] in
                        handler?.switchingSession = false
                        if let prompt { handler?.selected = .newSession(prompt) }
                    }
                ])
        }
    }

    /// The project, and the tracker item's reference when there's one: `app · #12`.
    private static func subtitle(_ project: String, _ reference: String?) -> String {
        [project, reference].compactMap { $0 }.joined(separator: " \u{00b7} ")
    }

    /// A status's color, as the sidebar's cards show it: needing input in the warning color, working in the accent,
    /// idle quiet.
    private static func tone(_ status: SessionStatus) -> PickerTone {
        switch status {
        case .needsInput: .warning
        case .working: .accent
        case .idle, .stopping: .quiet
        }
    }
}
