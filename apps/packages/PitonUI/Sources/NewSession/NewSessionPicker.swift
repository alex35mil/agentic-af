import PitonKit
import SwiftUI

/// The new-session flow before the prompt, as a selector over the window (`NewSessionPickerModel` builds its pages): a project
/// (favorites, recent projects, every project under the roots as a folder tree), the project's trust question when it
/// needs one (a dialog over the selector), then its tracker items or existing workers as steps. ↩ runs the entry's
/// action (Continue, an empty prompt, the tracker); ⌘↩ and ⌥↩ open an empty prompt in a new worker or the source; ⌥⌘↩
/// one in an existing worker; ⌘K lists them all. An entry for the project on screen (New Empty Session, from Tracker)
/// skips the projects: the selector stays hidden until it's needed. `open` gets the chosen prompt.
struct NewSessionPicker: View {
    @State private var flow: NewSessionPickerModel
    let close: () -> Void
    @Environment(ActionHandler.self) private var actions

    init(
        store: Store, start: PickerStart, open: @escaping (ChosenPrompt) -> Void,
        showSession: @escaping (SessionKey) -> Void, close: @escaping () -> Void
    ) {
        _flow = State(
            initialValue: NewSessionPickerModel(store: store, start: start, open: open, showSession: showSession))
        self.close = close
    }

    var body: some View {
        SelectorOverlay(model: flow.model, close: close)
            .opacity(flow.skipping ? 0 : 1)
            .allowsHitTesting(!flow.skipping)
            .task { await flow.start() }
            // Closed (Esc, ⌘W, a click outside, a pick): replies still in flight land nowhere.
            .onDisappear { flow.closing() }
            // The project's trust question, over the selector: the flow asks it, and its answer goes back to the flow.
            .onChange(of: flow.trust, initial: true) { _, needed in
                guard let needed else { return }
                actions.dialog = .trust(needed) { decision in
                    actions.dialog = nil
                    Task { await flow.answered(decision) }
                }
            }
    }
}
