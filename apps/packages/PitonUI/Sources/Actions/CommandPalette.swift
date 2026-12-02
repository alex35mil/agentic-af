import PitonKit
import SwiftUI

/// The command palette: a selector over what can run on the focus path it was opened from, each action a row with its
/// shortcuts as keycaps; ↩ runs it. The palette itself isn't listed. It closes before the action runs, so an action
/// that opens a modal opens it over the window, not over the palette.
struct CommandPalette: View {
    let handler: ActionHandler
    let path: [KeymapContext]
    @State private var model: SelectorModel

    init(handler: ActionHandler, path: [KeymapContext]) {
        self.handler = handler
        self.path = path
        _model = State(initialValue: SelectorModel(Self.page(handler: handler, path: path)))
    }

    var body: some View {
        PitonOverlay(close: close) {
            PitonSelector(model: model, close: close)
        }
    }

    private func close() {
        handler.palette = nil
    }

    /// What can run on `path`, each with every shortcut it has there.
    @MainActor
    private static func page(handler: ActionHandler, path: [KeymapContext]) -> SelectorPage {
        let keymap = handler.keymap
        let actions = AppAction.available(on: path, device: handler.store.device)
            .filter { $0 != .commandPalette && $0.context != .selector && handler.canRun($0, on: path) }
        let items = actions.map { action in
            SelectorItem(
                id: action.rawValue, title: action.title,
                accessories: keymap.sequences(for: action, on: path).map { .keys($0.sequence) },
                keywords: [action.context.title],
                actions: [
                    SelectorAction("Run") { [weak handler] in
                        handler?.palette = nil
                        handler?.perform(action, on: path)
                    }
                ])
        }
        return SelectorPage(
            title: "Commands", placeholder: "Search actions", sections: [SelectorSection(nil, items: items)],
            empty: "No matching actions")
    }
}
