import PitonKit
import SwiftUI

/// The command palette: a picker over what can run on the focus path it was opened from, each action a row with its
/// shortcuts as keycaps; ↩ runs it. The palette itself isn't listed. It closes before the action runs, so an action
/// that opens a modal opens it over the window, not over the palette.
struct CommandPalette: View {
    let handler: ActionHandler
    let path: [KeymapContext]
    @State private var model: PickerModel

    init(handler: ActionHandler, path: [KeymapContext]) {
        self.handler = handler
        self.path = path
        _model = State(initialValue: PickerModel(Self.page(handler: handler, path: path), keymap: handler.keymap))
    }

    var body: some View {
        PickerOverlay(model: model, close: close)
    }

    private func close() {
        handler.palette = nil
    }

    /// What can run on `path`, each with every shortcut it has there.
    @MainActor
    private static func page(handler: ActionHandler, path: [KeymapContext]) -> PickerPage {
        let keymap = handler.keymap
        let actions = AppAction.available(on: path, device: handler.store.device)
            .filter { $0 != .commandPalette && !$0.context.isWithin(.picker) && handler.canRun($0, on: path) }
        let items = actions.map { action in
            PickerItem(
                id: action.rawValue, title: action.title,
                accessories: keymap.sequences(for: action, on: path).map { .keys($0.sequence) },
                keywords: [action.context.title],
                actions: [
                    PickerAction(.paletteRunCommand) { [weak handler] in
                        handler?.palette = nil
                        handler?.perform(action, on: path)
                    }
                ])
        }
        return PickerPage(
            context: .commandPalette, title: "Commands", placeholder: "Search actions",
            sections: [PickerSection(nil, items: items)],
            empty: "No matching actions")
    }
}
