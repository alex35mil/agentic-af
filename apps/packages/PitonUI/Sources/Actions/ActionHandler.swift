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
    /// What the detail shows: a session (the one Stop Session stops), or a new session's prompt. Changing it closes the
    /// touch side panel of widgets and the Inspector: they were the old session's.
    var selected: Selected? {
        didSet {
            guard selected != oldValue else { return }
            contextShown = false
            if let inspector, !inspector.belongs(to: selection) { self.inspector = nil }
        }
    }
    /// The Inspector over the whole window, while one is open: one part of the selected session, looked into on its own
    /// (`RootView` shows it and hides the sidebar).
    var inspector: SessionInspector? {
        didSet { if inspector != oldValue { matcher.cancel() } }
    }
    /// On touch, the side panel of the session's widgets is slid in over the conversation (`SessionLayout`). The Mac's is always shown.
    var contextShown = false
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
    /// The dialog over the whole window, while one is open (`.windowDialog` draws it).
    var dialog: WindowDialog?
    /// A select's open menu, over the whole window (`.windowMenu` draws it).
    var menu: WindowMenu?
    /// The tooltip shown, over the whole window (`.windowTooltip` draws it).
    var tooltip: WindowTooltip?
    /// The prompt box's keys: each run bumps its count, and the box on screen opens what it names.
    private(set) var promptRequests = PromptRequests()
    /// What the prompt box on screen allows, as it last said: whether ↑ opens a queued message (empty, and something
    /// queued to open). Observed: iOS registers ↑'s shortcut only while it does (`TouchKeyShortcuts`).
    var promptBox = PromptBoxState()
    /// The conversation's keys: the last move asked for, which the conversation on screen makes.
    private(set) var scrollRequest: ScrollRequest?
    /// Projects whose stopped sessions the session list shows: the rows ⌥↓ and ⌥↑ move through follow it.
    private(set) var unfoldedProjects: Set<String> = []
    /// The palette is open, with the focus path it was opened from: it lists and runs what that path allows.
    var palette: [KeymapContext]?
    /// The session picker (⌘T) is open.
    var switchingSession = false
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

    /// From `app` to the focused context. While the Inspector shows, its context is the path's whatever keyboard focus
    /// says (a diagram has nothing to focus, and the hidden session's views mustn't take its keys); a later context
    /// inside it (a code browser's) is kept when focus is there.
    var path: [KeymapContext] {
        guard inspector != nil else { return focused.path }
        return focused.isWithin(.inspector) ? focused.path : KeymapContext.inspector.path
    }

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
        case .newSession, .newSessionFromTracker: return store.link == .connected
        // The project on screen's: none, nothing to start in.
        case .newSessionInCurrentProject, .newSessionFromTrackerInCurrentProject:
            return store.link == .connected && shownProject != nil
        case .renameSession: return store.link == .connected && selectedSession != nil
        case .stopSession: return activeSession != nil
        case .refreshCredentials: return store.link == .connected
        case .commandPalette: return palette == nil
        case .switchSession: return !switchingSession && !store.switchable.isEmpty
        case .nextSession, .previousSession: return !sessionOrder.isEmpty
        // The open picker's, while it's the topmost modal: its own moves (menus, folders, tabs), or the selected row's
        // or the page menu's entry for it (a row without one does nothing).
        case .changeProject, .pickerShowActions, .pickerShowMenu, .sessionShow, .projectChoose,
            .projectPromptInNewWorker,
            .projectPromptInSource, .projectPickTrackerIssue, .projectPromptInExistingWorker, .projectToggleFavorite,
            .projectSelectParentFolder,
            .folderToggle, .folderOpen, .folderClose, .copyAbsolutePath, .copyHomeRelativePath, .copyFolderName,
            .itemStartSession, .itemEditPrompt,
            .itemSwitchToSession, .itemPromptInItsWorker, .itemOpenPage, .itemCopyLink, .itemOpenBoardPage,
            .itemCopyBoardLink, .trackerPromptInNewWorker, .trackerNextTab, .trackerPreviousTab, .workerPromptHere,
            .paletteRunCommand:
            return activePicker?.model.canRun(action) ?? false
        // The box on the focus path: its selects and its file picker, unless a menu or a modal is open.
        case .changeModel, .changeThinking, .attachImages, .focusImages: return modals.isEmpty
        // The box on the focus path sends, unless a menu or a modal is open.
        case .steer, .followUp: return modals.isEmpty && menu == nil
        // The box on the focus path is empty, and its session has a queued message to open.
        case .editQueued: return modals.isEmpty && menu == nil && promptBox.editable
        // The box on the focus path holds a queued message.
        case .cancelEdit: return modals.isEmpty && menu == nil && promptBox.editing
        // The conversation on screen: a live session's, with no modal over it.
        case .scrollLineUp, .scrollLineDown, .scrollLinesUp, .scrollLinesDown, .scrollToBottom,
            .scrollToFirstResponse, .scrollToLastResponse:
            return modals.isEmpty && activeSession != nil
        // An Inspector is open, with no modal over it.
        case .closeInspector, .toggleInspectorView, .copyInspected: return modals.isEmpty && inspector != nil
        }
    }

    func perform(_ action: AppAction, on path: [KeymapContext]) {
        guard canRun(action, on: path) else { return }
        switch action {
        case .newSession:
            picking = PickerStart(goal: .prompt(.newWorker), start: .projects(selected: shownProject))
        case .newSessionFromTracker:
            picking = PickerStart(goal: .tracker, start: .projects(selected: shownProject))
        case .newSessionInCurrentProject:
            guard let project = shownProject else { return }
            picking = PickerStart(goal: .prompt(.newWorker), start: .currentProject(project))
        case .newSessionFromTrackerInCurrentProject:
            guard let project = shownProject else { return }
            picking = PickerStart(goal: .tracker, start: .currentProject(project))
        case .changeProject, .pickerShowActions, .pickerShowMenu, .sessionShow, .projectChoose,
            .projectPromptInNewWorker,
            .projectPromptInSource, .projectPickTrackerIssue, .projectPromptInExistingWorker, .projectToggleFavorite,
            .projectSelectParentFolder,
            .folderToggle, .folderOpen, .folderClose, .copyAbsolutePath, .copyHomeRelativePath, .copyFolderName,
            .itemStartSession, .itemEditPrompt,
            .itemSwitchToSession, .itemPromptInItsWorker, .itemOpenPage, .itemCopyLink, .itemOpenBoardPage,
            .itemCopyBoardLink, .trackerPromptInNewWorker, .trackerNextTab, .trackerPreviousTab, .workerPromptHere,
            .paletteRunCommand:
            activePicker?.model.run(action)
        case .renameSession: renaming = selectedSession
        case .stopSession: stopping = activeSession
        case .refreshCredentials: refreshingCredentials = true
        case .commandPalette: palette = path
        case .switchSession: switchingSession = true
        case .nextSession: moveSelection(by: 1)
        case .previousSession: moveSelection(by: -1)
        case .changeModel: promptRequests.model += 1
        case .changeThinking: promptRequests.thinking += 1
        case .attachImages: promptRequests.images += 1
        case .focusImages: promptRequests.focusImages += 1
        case .editQueued: promptRequests.editQueued += 1
        case .cancelEdit: promptRequests.cancelEdit += 1
        case .steer: promptRequests.send = PromptRequests.Send(mode: .steer, count: promptRequests.send.count + 1)
        case .followUp:
            promptRequests.send = PromptRequests.Send(mode: .followUp, count: promptRequests.send.count + 1)
        case .scrollLineUp: scroll(.lines(-1))
        case .scrollLineDown: scroll(.lines(1))
        case .scrollLinesUp: scroll(.lines(-AppAction.scrollStep))
        case .scrollLinesDown: scroll(.lines(AppAction.scrollStep))
        case .scrollToBottom: scroll(.bottom)
        case .scrollToFirstResponse: scroll(.firstResponse)
        case .scrollToLastResponse: scroll(.lastResponse)
        case .closeInspector: inspector = nil
        case .toggleInspectorView: inspector = inspector?.toggled()
        case .copyInspected:
            guard let inspector else { return }
            Pasteboard.copy(inspector.copyText)
            copiedInspected += 1
        }
    }

    /// Opens `subject` of the selected session in the Inspector.
    func inspect(_ subject: SessionInspector.Subject) {
        guard let selection else { return }
        inspector = SessionInspector(session: selection, subject: subject)
    }

    /// The keys the window and Edit menus own (reserved: no binding may take them) that the Inspector answers while it's
    /// open and no modal is over it: ⌘W closes it, ⌘C copies what it shows unless text is selected (part of a
    /// diagram's source), which the Edit menu's Copy copies. The window's key handling asks here before the menus, as it
    /// asks the modals; false lets the key go on.
    func pressInInspector(_ chord: KeyChord, textSelected: Bool) -> Bool {
        guard modals.isEmpty, inspector != nil else { return false }
        switch chord {
        case KeyChord(.w, [.command]): perform(.closeInspector, on: path)
        case KeyChord(.c, [.command]) where !textSelected: perform(.copyInspected, on: path)
        default: return false
        }
        return true
    }

    /// Bumped by each Copy Inspected (⌘C): the Inspector's copy button shows its check.
    private(set) var copiedInspected = 0

    private func scroll(_ move: ScrollRequest.Move) {
        scrollRequest = ScrollRequest(move: move, count: (scrollRequest?.count ?? 0) + 1)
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
        picking = PickerStart(goal: .prompt(.newWorker), start: .projects(selected: project))
    }

    /// Opens a new session's prompt directly: in an existing worker ("New session in this worker").
    func newPrompt(_ session: NewSession) {
        picking = nil
        selected = .newSession(NewPrompt(session: session))
    }

    /// The open pickers, in the order they opened, each with its modal id: the topmost one, while no other modal is
    /// over it, takes the picker's keys.
    private var pickers: [(id: UUID, model: PickerModel, close: () -> Void)] = []

    /// The picker the keys go to: the last opened, when it's the topmost modal.
    var activePicker: (model: PickerModel, close: () -> Void)? {
        guard let top = pickers.last, modals.topID == top.id else { return nil }
        return (top.model, top.close)
    }

    /// A picker opening (its modal id is the one it joined the modal stack with).
    func register(picker model: PickerModel, id: UUID, close: @escaping () -> Void) {
        pickers.removeAll { $0.id == id }
        pickers.append((id, model, close))
    }

    func unregister(picker id: UUID) {
        pickers.removeAll { $0.id == id }
    }

    /// A key while a picker is on top, before the modal stack and the keymap: Esc closes its menu, else steps back,
    /// else closes it; ⌘W closes its menu, else closes it; any other key runs what it's bound to on the picker's page and
    /// selected row (`PickerModel.boundAction`). A bound action the row doesn't have takes the key and does nothing,
    /// except one that gives its key back (→ and ← while a query is typed: the caret's). True when the key was the
    /// picker's.
    func pressInPicker(_ chord: KeyChord) -> Bool {
        guard let picker = activePicker, !ShortcutRecording.shared.isRecording else { return false }
        if chord == KeyChord(.escape) {
            switch picker.model.back() {
            case .closedMenu, .steppedBack: break
            case .close: picker.close()
            }
            return true
        }
        if chord == KeyChord(.w, [.command]) {
            switch picker.model.menu {
            case .some: picker.model.closeMenu()
            case nil: picker.close()
            }
            return true
        }
        guard let action = picker.model.boundAction(chord) else { return false }
        switch action.pickerUse {
        // The window's, the prompt's, the conversation's: not the picker's to run.
        case .none: return false
        case .move, .entry:
            if picker.model.run(action) { return true }
            return !action.passesThroughWhenUnavailable
        }
    }

    /// Whether the window's keys go to the keymap: not while Settings records a shortcut or a modal is open.
    var dispatching: Bool { !ShortcutRecording.shared.isRecording && modals.isEmpty }

    /// A pressed chord: what the matcher decides for the focus path. An action runs only when it can; one that can't
    /// still takes the key, so it never falls through to a menu item the keymap gave another meaning.
    func press(_ chord: KeyChord) -> SequenceMatcher.Outcome {
        guard dispatching else { return .passThrough }
        let outcome = matcher.press(chord, keymap: keymap, path: path)
        if case .run(let action) = outcome {
            // A key that only sometimes means an action (↑ edits a queued message only in an empty box) goes on to the
            // focused view when it can't run.
            if action.passesThroughWhenUnavailable, !canRun(action, on: path) { return .passThrough }
            perform(action, on: path)
        }
        return outcome
    }

    func cancelPending() {
        matcher.cancel()
    }

    /// The rows the session list shows, in its order: each project's drafts, then its sessions, its stopped ones only
    /// while it's unfolded.
    private var sessionOrder: [SessionListRow] {
        store.projects.flatMap { project in
            let drafts = project.drafts.compactMap { draft in NewPrompt(draft: draft).map(SessionListRow.draft) }
            let sessions = shownRows(in: project).flatMap(\.sessions).map { SessionListRow.session($0.key) }
            return drafts + sessions
        }
    }

    /// A project's rows the list shows, top to bottom: its stopped sessions only while it's unfolded, in a group too;
    /// a group with none of its sessions shown is left out.
    func shownRows(in project: ProjectGroup) -> [ProjectRow] {
        let unfolded = unfoldedProjects.contains(project.path)
        let shown = { (session: SessionEntry) in !session.isStopped || unfolded }
        return project.rows.compactMap { row -> ProjectRow? in
            switch row {
            case .session(let session):
                return shown(session) ? row : nil
            case .group(let group):
                return group.filtered(shown).map(ProjectRow.group)
            }
        }
    }

    /// Shows or hides a project's stopped sessions in the list.
    func toggleStopped(in project: String) {
        if unfoldedProjects.contains(project) {
            unfoldedProjects.remove(project)
        } else {
            unfoldedProjects.insert(project)
        }
    }

    /// The next or previous row the list shows, stopping at the ends; the first when the selection isn't shown.
    private func moveSelection(by offset: Int) {
        let rows = sessionOrder
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.matches(selected) }
        let next = index.map { min(max($0 + offset, 0), rows.count - 1) } ?? 0
        switch rows[next] {
        case .session(let key): selected = .session(key)
        case .draft(let prompt):
            // The open draft keeps its unsaved state.
            guard !rows[next].matches(selected) else { return }
            selected = .newSession(prompt)
        }
    }
}

/// A row the session list shows: a session, or a draft (a session not created yet).
enum SessionListRow {
    case session(SessionKey)
    case draft(NewPrompt)

    /// Whether it's what the detail shows.
    func matches(_ selected: Selected?) -> Bool {
        switch (self, selected) {
        case (.session(let key), .session(let shown)?): key == shown
        case (.draft(let prompt), .newSession(let shown)?): prompt.id == shown.id
        case (.session, .newSession?), (.session, nil), (.draft, .session?), (.draft, nil): false
        }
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
    /// Sent as it opens (a tracker item's Start), or when the user submits it. Once sent, it's `afterEditing`
    /// (`sent`): a view built again for it (a failed send, the screen rebuilt) doesn't send it twice.
    private(set) var sending: ChosenPrompt.Sending

    /// The same prompt, sent already: from here on, the user's submit sends it again.
    var sent: NewPrompt {
        var prompt = self
        prompt.sending = .afterEditing
        return prompt
    }

    init(session: NewSession, text: String = "", sending: ChosenPrompt.Sending = .afterEditing) {
        self.id = UUID().uuidString
        self.session = session
        self.text = text
        self.saved = false
        self.sending = sending
    }

    /// A prompt the new-session flow chose.
    init(_ chosen: ChosenPrompt) {
        self.init(session: chosen.session, text: chosen.text, sending: chosen.sending)
    }

    /// A saved new-session draft.
    init?(draft: Draft) {
        guard case .newSession(let session) = draft.target else { return nil }
        self.id = draft.key
        self.session = session
        self.text = draft.text
        self.saved = true
        self.sending = .afterEditing
    }
}

/// A move the keys asked of the conversation on screen. `count` tells a repeat of the same move from the last one.
struct ScrollRequest: Equatable {
    /// What the conversation works out into a `ConversationMove`: a line is its body text's.
    enum Move: Equatable {
        /// Down by this many lines, up when negative.
        case lines(Int)
        case bottom
        case firstResponse
        case lastResponse
    }

    let move: Move
    let count: Int
}

/// What the prompt box on screen allows the keys.
struct PromptBoxState: Equatable {
    /// ↑ opens the queued message closest to it: the box is empty, and its session has one that can be edited.
    var editable = false
    /// Esc cancels: a queued message is open in it.
    var editing = false
}

/// Requests from the keys for the prompt box on screen: each count's change opens that control.
struct PromptRequests: Equatable {
    var model = 0
    var thinking = 0
    var images = 0
    var focusImages = 0
    /// The box sends: as a steer or a follow-up while the agent works, a message when it's idle.
    var send = Send(mode: .steer, count: 0)
    /// The box opens the queued message closest to it.
    var editQueued = 0
    /// The box leaves the queued message open in it as it was.
    var cancelEdit = 0

    struct Send: Equatable {
        let mode: SendMode
        let count: Int
    }
}

/// The new-session flow opening: how it was entered, and the project on screen, if any.
struct PickerStart: Identifiable, Hashable {
    /// Where the trigger goes once there's a project: an empty prompt (New Session), or the tracker step.
    let goal: NewSessionFlow.Goal
    let start: Start
    let id = UUID()

    /// Where the flow starts: on the projects (the one on screen, if any, selected), or straight on the project on
    /// screen (the "in current project" triggers).
    enum Start: Hashable {
        case projects(selected: String?)
        case currentProject(String)
    }

    /// The project the flow starts with: the one it opens, or the one selected on the projects.
    var project: String? {
        switch start {
        case .projects(let selected): selected
        case .currentProject(let project): project
        }
    }
}

extension View {
    /// Makes a presented modal closable with Esc and ⌘W: while `isPresented`, it's on the window's modal stack, and
    /// those keys run `close`. Put it where the modal is presented (a sheet, an alert, an overlay); a sheet's own
    /// content adds `.modalKeys()` too, for iOS.
    func modalDismissal(isPresented: Bool, close: @escaping () -> Void) -> some View {
        modifier(ModalDismissal(isPresented: isPresented, given: nil, close: close))
    }

    /// The same, under the modal id the caller holds: a picker registers that id with the handler, which hands it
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
