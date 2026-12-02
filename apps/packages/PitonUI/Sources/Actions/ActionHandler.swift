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
    /// What the detail shows: a session (the one Stop Session stops), or a new session's prompt.
    var selected: Selected?
    /// The new-session flow's picker, while it's shown: the project it starts on.
    var picking: PickerStart?
    /// The session the stop confirmation asks about.
    var stopping: SessionEntry?
    /// The session the rename field is for.
    var renaming: SessionEntry?
    /// The session the delete confirmation asks about.
    var deleting: SessionEntry?
    /// The worker the delete confirmation is for: its path.
    var deletingWorker: WorkerToDelete?
    /// The Refresh Credentials sheet is open.
    var refreshingCredentials = false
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

    /// The selected session's key, when a session is selected.
    var selection: SessionKey? {
        switch selected {
        case .session(let key): key
        case .newSession, nil: nil
        }
    }

    /// The selected session, in any state.
    var selectedSession: SessionEntry? {
        selection.flatMap { key in store.sessions.first { $0.key == key } }
    }

    /// The project of what's on screen: a session's, or a new session's. The picker starts on it.
    var shownProject: String? {
        switch selected {
        case .session: selectedSession?.project
        case .newSession(let prompt): prompt.session.project
        case nil: nil
        }
    }

    /// Shows `key`.
    func select(_ key: SessionKey) { selected = .session(key) }

    /// The selected session, while it's live.
    var activeSession: SessionEntry? {
        selectedSession.flatMap { $0.live != nil ? $0 : nil }
    }

    /// Whether `action` can run now on `path`.
    func canRun(_ action: AppAction, on path: [KeymapContext]) -> Bool {
        guard action.devices.contains(store.device), path.contains(action.context) else { return false }
        switch action {
        case .newSession: return store.link == .connected
        case .renameSession: return store.link == .connected && selectedSession != nil
        case .stopSession: return activeSession != nil
        case .refreshCredentials: return store.link == .connected
        case .commandPalette: return palette == nil
        case .nextSession, .previousSession: return !sessionOrder.isEmpty
        // The picker's own: it runs them (`PickerActions`) while it's open.
        case .newSessionContinue, .newSessionNewWorker, .newSessionSource, .newSessionExistingWorker,
            .newSessionActions:
            return pickerActions?.canRun(action) ?? false
        // The open selector's: it runs them while it's the topmost modal.
        case .selectorSecondary, .selectorTertiary, .selectorActions, .selectorMenu:
            return activeSelector != nil
        }
    }

    func perform(_ action: AppAction, on path: [KeymapContext]) {
        guard canRun(action, on: path) else { return }
        switch action {
        case .newSession: picking = PickerStart(project: shownProject)
        case .newSessionContinue, .newSessionNewWorker, .newSessionSource, .newSessionExistingWorker,
            .newSessionActions:
            pickerActions?.perform(action)
        case .renameSession: renaming = selectedSession
        case .stopSession: stopping = activeSession
        case .refreshCredentials: refreshingCredentials = true
        case .commandPalette: palette = path
        case .nextSession: moveSelection(by: 1)
        case .previousSession: moveSelection(by: -1)
        case .selectorSecondary: activeSelector?.model.run(.secondary)
        case .selectorTertiary: activeSelector?.model.run(.tertiary)
        case .selectorActions: activeSelector?.model.open(.actions)
        case .selectorMenu: activeSelector?.model.open(.selector)
        }
    }

    /// Runs `action` from a button or menu in the focused path.
    func perform(_ action: AppAction) { perform(action, on: path) }

    func canRun(_ action: AppAction) -> Bool { canRun(action, on: path) }

    /// Asks before stopping a session other than the active one (a list row's menu): the same confirmation.
    func confirmStop(_ session: SessionEntry) {
        stopping = session
    }

    /// Renames a session other than the selected one (a list row's menu).
    func rename(_ session: SessionEntry) {
        renaming = session
    }

    /// Asks before deleting a session for good.
    func confirmDelete(_ session: SessionEntry) {
        deleting = session
    }

    /// Opens the worker deletion's confirmation for the worker a session runs in.
    func confirmDeleteWorker(of session: SessionEntry) {
        guard let workspace = session.workspace, case .worker = session.checkout else { return }
        deletingWorker = WorkerToDelete(path: workspace)
    }

    /// Opens the new-session flow on `project`.
    func create(in project: String?) {
        picking = PickerStart(project: project)
    }

    /// Opens a new session's prompt directly: in an existing worker ("New session in this worker").
    func newPrompt(_ session: NewSession) {
        picking = nil
        selected = .newSession(NewPrompt(session: session))
    }

    /// The open picker's actions, while it's shown: the keymap's picker context runs them.
    var pickerActions: PickerActions?

    /// The open selectors, in the order they opened, each with its modal id: the topmost one, while no other modal is
    /// over it, takes the selector's keys.
    private var selectors: [(id: UUID, model: SelectorModel, close: () -> Void)] = []

    /// The selector the keys go to: the last opened, when it's the topmost modal.
    var activeSelector: (model: SelectorModel, close: () -> Void)? {
        guard let top = selectors.last, modals.topID == top.id else { return nil }
        return (top.model, top.close)
    }

    /// A selector opening (its modal id is the one it joined the modal stack with).
    func register(selector model: SelectorModel, id: UUID, close: @escaping () -> Void) {
        selectors.removeAll { $0.id == id }
        selectors.append((id, model, close))
    }

    func unregister(selector id: UUID) {
        selectors.removeAll { $0.id == id }
    }

    /// A key while a selector is on top, before the modal stack and the keymap: Esc closes its menu, else steps back,
    /// else closes it; ⌘W closes it; its context's bindings (⌘↩, ⌥↩, ⌘K, ⇧⌘K) run its actions. ↩ and the
    /// arrows are its view's own (the search field's). True when the key was the selector's.
    func pressInSelector(_ chord: KeyChord) -> Bool {
        guard let selector = activeSelector, !ShortcutRecording.shared.isRecording else { return false }
        if chord == KeyChord(.escape) {
            switch selector.model.back() {
            case .closedMenu, .steppedBack: break
            case .close: selector.close()
            }
            return true
        }
        if chord == KeyChord(.w, [.command]) {
            selector.close()
            return true
        }
        let path = KeymapContext.selector.path
        switch keymap.resolve(KeySequence(chord), on: path) {
        case .action(let action) where action.context == .selector:
            perform(action, on: path)
            return true
        case .action, .prefix, .off, .unbound:
            return false
        }
    }

    /// Whether the window's keys go to the keymap: not while Settings records a shortcut or a modal is open.
    var dispatching: Bool { !ShortcutRecording.shared.isRecording && modals.isEmpty }

    /// The open picker's keys, while it's the topmost modal: its keymap context's bindings (↩, ⌘↩, ⌥↩, ⌥⌘↩, ⌘K)
    /// run its actions; Esc goes back a step before it closes the picker. True when the key was the picker's.
    func pressInPicker(_ chord: KeyChord) -> Bool {
        guard let picker = pickerActions, !ShortcutRecording.shared.isRecording, picker.isTopmost else { return false }
        if chord == KeyChord(.escape), picker.back() { return true }
        let path = KeymapContext.newSessionPicker.path
        switch keymap.resolve(KeySequence(chord), on: path) {
        // Only while the picker can run it: on the tracker step, ↩ and the arrows are its list's.
        case .action(let action) where action.context == .newSessionPicker && canRun(action, on: path):
            perform(action, on: path)
            return true
        case .action, .prefix, .off, .unbound:
            return false
        }
    }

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
        selected = .session(keys[next])
    }
}

/// What the detail shows.
enum Selected: Hashable {
    case session(SessionKey)
    /// A session not created yet: its prompt, saved as a draft once it has text.
    case newSession(NewPrompt)
}

/// A new session's prompt box: its draft key (the box's own id, or a saved draft's), its choices, and the text it
/// starts with.
struct NewPrompt: Hashable, Identifiable {
    let id: String
    var session: NewSession
    var text: String
    /// Whether the host has it as a draft already (opened from the sidebar), or it's new (its text, like an item's
    /// prompt, is saved once the user types or submits).
    let saved: Bool

    init(session: NewSession, text: String = "") {
        self.id = UUID().uuidString
        self.session = session
        self.text = text
        self.saved = false
    }

    /// A saved new-session draft.
    init?(draft: Draft) {
        guard case .newSession(let project, let checkout, let mode, let item) = draft.target else { return nil }
        self.id = draft.key
        self.session = NewSession(project: project, checkout: checkout, mode: mode, item: item)
        self.text = draft.text
        self.saved = true
    }
}

/// The new-session picker opening: the project it starts on, if any.
struct PickerStart: Identifiable, Hashable {
    var project: String?
    let id = UUID()
}

/// What the open picker can do now: its window registers it so the keymap's picker context reaches it.
@MainActor
protocol PickerActions: AnyObject {
    func canRun(_ action: AppAction) -> Bool
    func perform(_ action: AppAction)
    /// Goes back a step (the tracker step to the projects); false when there's no step to go back to.
    func back() -> Bool
    /// Whether the picker is the topmost modal (none of its own sheets is open over it).
    var isTopmost: Bool { get }
}

extension View {
    /// Makes a presented modal closable with Esc and ⌘W: while `isPresented`, it's on the window's modal stack, and
    /// those keys run `close`. Put it where the modal is presented (a sheet, an alert, an overlay); a sheet's own
    /// content adds `.modalKeys()` too, for iOS.
    func modalDismissal(isPresented: Bool, close: @escaping () -> Void) -> some View {
        modifier(ModalDismissal(isPresented: isPresented, given: nil, close: close))
    }

    /// The same, under the modal id the caller holds: a selector registers that id with the handler, which hands it
    /// keys only while it's the topmost modal.
    func modalDismissal(isPresented: Bool, id: UUID, close: @escaping () -> Void) -> some View {
        modifier(ModalDismissal(isPresented: isPresented, given: id, close: close))
    }

    /// iOS: Esc and ⌘W as hidden shortcuts in a modal's own content (a sheet is outside the window's view tree), closing
    /// the window's topmost modal. The Mac's window key monitor already sees a sheet's keys.
    func modalKeys() -> some View {
        modifier(ModalKeys())
    }
}

private struct ModalDismissal: ViewModifier {
    let isPresented: Bool
    let given: UUID?
    let close: () -> Void
    @Environment(ActionHandler.self) private var handler: ActionHandler?
    @State private var own = UUID()

    private var id: UUID { given ?? own }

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

/// A worker whose deletion is being confirmed.
struct WorkerToDelete: Identifiable, Hashable {
    let path: String
    var id: String { path }
}

/// Whether Settings is recording a shortcut: the app's shortcuts are suspended meanwhile, so a bound chord reaches
/// the recorder instead of running its action.
@MainActor
@Observable
public final class ShortcutRecording {
    public static let shared = ShortcutRecording()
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
