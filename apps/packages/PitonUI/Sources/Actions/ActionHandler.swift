import PitonKit
import SwiftUI

/// Runs the window's actions (`AppAction`): menus, the command palette, buttons, and shortcuts all go through
/// `perform`. Owns the window state those actions change (the selected session, the new-session sheet, the stop
/// confirmation, the palette) and the key matching: the focus path and the pending sequence. `RootView` creates one and
/// publishes it to the menus (`focusedSceneValue`) and its views (the environment).
@MainActor
@Observable
public final class ActionHandler {
    let store: Store
    /// The selected session: the one shown, and the one Stop Session stops.
    var selection: SessionKey?
    /// The new-session sheet is shown.
    var creating = false
    /// The session the stop confirmation asks about.
    var stopping: SessionInfo?
    /// The palette is open, with the focus path it was opened from: it lists and runs what that path allows.
    var palette: [KeymapContext]?
    /// The innermost context keyboard focus is in (`app` when it's in none).
    var focused: KeymapContext = .app {
        didSet { if focused != oldValue { matcher.cancel() } }
    }
    /// The key sequence typed so far.
    private(set) var matcher = SequenceMatcher()
    /// The window's open modals: Esc and ⌘W close the topmost.
    let modals = ModalStack()

    init(store: Store) {
        self.store = store
    }

    var keymap: Keymap { store.keymap }

    /// From `app` to the focused context.
    var path: [KeymapContext] { focused.path }

    /// The chords of a sequence waiting for its next key.
    var pending: [KeyChord]? {
        switch matcher.state {
        case .idle: nil
        case .pending(let chords): chords
        }
    }

    /// The selected session, while it's live.
    var activeSession: SessionInfo? {
        selection.flatMap { key in store.sessions.first { $0.key == key } }
    }

    /// Whether `action` can run now on `path`.
    func canRun(_ action: AppAction, on path: [KeymapContext]) -> Bool {
        guard action.devices.contains(store.device), path.contains(action.context) else { return false }
        switch action {
        case .newSession: return store.link == .connected
        case .stopSession: return activeSession != nil
        case .commandPalette: return palette == nil
        case .nextSession, .previousSession: return !sessionOrder.isEmpty
        }
    }

    func perform(_ action: AppAction, on path: [KeymapContext]) {
        guard canRun(action, on: path) else { return }
        switch action {
        case .newSession: creating = true
        case .stopSession: stopping = activeSession
        case .commandPalette: palette = path
        case .nextSession: moveSelection(by: 1)
        case .previousSession: moveSelection(by: -1)
        }
    }

    /// Runs `action` from a button or menu in the focused path.
    func perform(_ action: AppAction) { perform(action, on: path) }

    func canRun(_ action: AppAction) -> Bool { canRun(action, on: path) }

    /// Asks before stopping a session other than the active one (a list row's menu): the same confirmation.
    func confirmStop(_ session: SessionInfo) {
        stopping = session
    }

    /// Whether the window's keys go to the keymap: not while Settings records a shortcut or a modal is open.
    var dispatching: Bool { !ShortcutRecorder.shared.isRecording && modals.isEmpty }

    /// A pressed chord: what the matcher decides for the focus path. An action runs only when it can; one that can't
    /// still takes the key, so it never falls through to a menu item the keymap gave another meaning.
    func press(_ chord: KeyChord) -> SequenceMatcher.Outcome {
        guard dispatching else { return .passThrough }
        let outcome = matcher.press(chord, keymap: keymap, path: path)
        if case .run(let action) = outcome { perform(action, on: path) }
        return outcome
    }

    func cancelPending() {
        matcher.cancel()
    }

    /// The sessions in list order.
    private var sessionOrder: [SessionKey] {
        store.projects.flatMap(\.checkouts).flatMap(\.sessions).map(\.key)
    }

    private func moveSelection(by offset: Int) {
        let keys = sessionOrder
        guard !keys.isEmpty else { return }
        let index = selection.flatMap { keys.firstIndex(of: $0) }
        let next = index.map { min(max($0 + offset, 0), keys.count - 1) } ?? 0
        selection = keys[next]
    }
}

extension View {
    /// Makes a presented modal closable with Esc and ⌘W: while `isPresented`, it's on the window's modal stack, and
    /// those keys run `close`. Put it where the modal is presented (a sheet, an alert, an overlay); a sheet's own
    /// content adds `.modalKeys()` too, for iOS.
    func modalDismissal(isPresented: Bool, close: @escaping () -> Void) -> some View {
        modifier(ModalDismissal(isPresented: isPresented, close: close))
    }

    /// iOS: Esc and ⌘W as hidden shortcuts in a modal's own content (a sheet is outside the window's view tree), closing
    /// the window's topmost modal. The Mac's window key monitor already sees a sheet's keys.
    func modalKeys() -> some View {
        modifier(ModalKeys())
    }
}

private struct ModalDismissal: ViewModifier {
    let isPresented: Bool
    let close: () -> Void
    @Environment(ActionHandler.self) private var handler: ActionHandler?
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented, initial: true) { _, presented in
                if presented { handler?.modals.push(id, close: close) } else { handler?.modals.remove(id) }
            }
            .onDisappear { handler?.modals.remove(id) }
    }
}

private struct ModalKeys: ViewModifier {
    @Environment(ActionHandler.self) private var handler: ActionHandler?

    func body(content: Content) -> some View {
        #if os(iOS)
            content.background {
                if let handler {
                    ModalKeyButtons(modals: handler.modals)
                }
            }
        #else
            content
        #endif
    }
}

/// Hidden Esc and ⌘W buttons that close the topmost modal.
struct ModalKeyButtons: View {
    let modals: ModalStack

    var body: some View {
        ZStack {
            Button("") { modals.closeTop() }.keyboardShortcut(.escape, modifiers: [])
            Button("") { modals.closeTop() }.keyboardShortcut("w", modifiers: .command)
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Whether Settings is recording a shortcut: the app's shortcuts are suspended meanwhile, so a bound chord reaches
/// the recorder instead of running its action.
@MainActor
@Observable
public final class ShortcutRecorder {
    public static let shared = ShortcutRecorder()
    public internal(set) var isRecording = false
}

extension FocusedValues {
    /// The focused window's action handler, for the menus.
    @Entry var actionHandler: ActionHandler?
    /// The innermost keymap context keyboard focus is in; nil: only the window's.
    @Entry var keymapContext: KeymapContext?
}

extension View {
    /// Makes this view a keymap context: while keyboard focus is inside it, it's on the focus path.
    func keymapContext(_ context: KeymapContext) -> some View {
        focusedValue(\.keymapContext, context)
    }
}
