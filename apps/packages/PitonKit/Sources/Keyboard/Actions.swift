import Foundation

/// Where bindings apply. `app` is the window; the others are views inside it, active while keyboard focus is inside
/// them. They form a tree fixed here: a new context (a diff view, a picker) is a case under the one it lives in.
public enum KeymapContext: String, CaseIterable, Sendable, Hashable {
    case app
    case sessionList = "session_list"
    case conversation
    /// Any selector: a search over a list with its actions (the command palette, the new-session flow).
    case selector
    /// A prompt box with keyboard focus: a new session's, a failed first run's, a live session's (inside its
    /// conversation).
    case prompt
    /// The Inspector: the full-window view of one part of a session (a diagram). Active while it shows, wherever
    /// keyboard focus is; a later kind (code, a diff) is a context inside it that binds its keys its own way.
    case inspector

    public var parent: KeymapContext? {
        switch self {
        case .app: nil
        case .sessionList, .conversation, .selector, .inspector: .app
        // A live session's box is in its conversation; a new session's box has no conversation around it, and the
        // conversation's bindings apply to any box all the same.
        case .prompt: .conversation
        }
    }

    /// From `app` down to this context.
    public var path: [KeymapContext] {
        var path = [self]
        while let parent = path.first?.parent { path.insert(parent, at: 0) }
        return path
    }

    /// Whether this context can hold a focused text field, which takes keys without ⌘, ⌃, or ⌥.
    public var acceptsText: Bool {
        switch self {
        // The window holds every field.
        case .app: true
        case .sessionList: false
        // The composer.
        case .conversation: true
        // Its search field has focus.
        case .selector: true
        // The box's text.
        case .prompt: true
        // A diagram: nothing to type in.
        case .inspector: false
        }
    }

    /// Whether `self` is `other` or inside it.
    public func isWithin(_ other: KeymapContext) -> Bool { path.contains(other) }

    /// Whether binding `action` to a sequence starting with `chord` here would take a key the focused text field types:
    /// one without ⌘, ⌃, or ⌥ that isn't a function key, where a field can have focus. In the prompt box, Return types
    /// nothing (it sends; ⇧↩ breaks the line), and an action that passes its key on when it can't run (↑ to edit a
    /// queued message, only in an empty box) leaves the caret its keys.
    public func takesTyping(_ chord: KeyChord, for action: AppAction) -> Bool {
        guard !chord.hasCommandModifier, !chord.key.isFunctionKey, acceptsText else { return false }
        switch self {
        case .prompt: return chord != KeyChord(.return) && !action.passesThroughWhenUnavailable
        case .app, .sessionList, .conversation, .selector, .inspector: return true
        }
    }

    public var title: String {
        switch self {
        case .app: "Everywhere"
        case .sessionList: "Session list"
        case .conversation: "Conversation"
        case .selector: "Selectors"
        case .prompt: "Prompt box"
        case .inspector: "Inspector"
        }
    }
}

/// Every action the apps run. Every decision about one is an exhaustive switch, so a new case needs a title, a
/// context, devices, and a handler before it compiles. Default keys live in `Keymap.defaults`, not here.
public enum AppAction: String, CaseIterable, Sendable, Hashable, Identifiable {
    case newSession = "new_session"
    /// An empty prompt for the project on screen; with none, the projects first, ↩ opening an empty prompt.
    case newEmptySession = "new_empty_session"
    /// The tracker step for the project on screen; with none, the projects first, ↩ going to their tracker.
    case newSessionFromTracker = "new_session_from_tracker"
    /// The same, opening on the Recent list instead of Priority.
    case newSessionFromRecent = "new_session_from_recent"
    /// In the new-session flow, a prompt in one of the selected project's existing workers: the project row's action
    /// beyond the three slots (Continue, New Worker, Source), with its own binding.
    case newSessionExistingWorker = "new_session_existing_worker"
    /// In the new-session flow, the projects over the current step: another project, then on as the flow was going.
    case changeProject = "change_project"
    /// Renames the active session.
    case renameSession = "rename_session"
    /// Stops the active session: the one selected and shown.
    case stopSession = "stop_session"
    /// Picks up rotated credentials: the host clears the chosen secrets from its credential proxy's cache and restarts
    /// the sessions that use them, once they're idle.
    case refreshCredentials = "refresh_credentials"
    case commandPalette = "command_palette"
    /// The session picker: the live sessions, the ones needing input first, then working, then idle.
    case switchSession = "switch_session"
    case nextSession = "next_session"
    case previousSession = "previous_session"
    /// A selector's selected row: its second action (the first is ↩).
    case selectorSecondary = "selector_secondary"
    /// A selector's selected row: its third action.
    case selectorTertiary = "selector_tertiary"
    /// A selector's selected row: every action, in a menu.
    case selectorActions = "selector_actions"
    /// A selector's own menu: what it offers besides the rows (filters, other places), when it has one.
    case selectorMenu = "selector_menu"
    /// The prompt box's model picker, opened.
    case changeModel = "change_model"
    /// The prompt box's thinking-level picker, opened.
    case changeThinking = "change_thinking"
    /// The prompt box's file picker for images.
    case attachImages = "attach_images"
    /// The prompt box's images, by keyboard: the first one selected, to move over and delete.
    case focusImages = "focus_images"
    /// Sends the prompt box: a steer while the agent works, a message when it's idle.
    case steer
    /// Sends the prompt box as a follow-up while the agent works (after its run), a message when it's idle.
    case followUp = "follow_up"
    /// In an empty prompt box: opens the queued message closest to the box for editing.
    case editQueued = "edit_queued"
    /// While a queued message is open in the prompt box: leaves it as it was, and the box gets back what it had.
    case cancelEdit = "cancel_edit"
    /// The conversation on screen, up or down by one line (`ConversationMove`).
    case scrollLineUp = "scroll_line_up"
    case scrollLineDown = "scroll_line_down"
    /// The conversation on screen, up or down by `AppAction.scrollStep` lines.
    case scrollLinesUp = "scroll_lines_up"
    case scrollLinesDown = "scroll_lines_down"
    /// The conversation on screen to its end, following it again.
    case scrollToBottom = "scroll_to_bottom"
    /// The first or last agent response of the latest turn to the top of the conversation on screen.
    case scrollToFirstResponse = "scroll_to_first_response"
    case scrollToLastResponse = "scroll_to_last_response"
    /// Back to the session from the Inspector.
    case closeInspector = "close_inspector"
    /// The Inspector's other view of what it shows (a diagram's drawing or source).
    case toggleInspectorView = "toggle_inspector_view"
    /// Copies what the Inspector shows (a diagram's source).
    case copyInspected = "copy_inspected"

    /// The lines `scrollLinesUp` and `scrollLinesDown` move, as pi.nvim's history scroll.
    public static let scrollStep = 15

    public var id: Self { self }

    public var title: String {
        switch self {
        case .newSession: "New Session"
        case .newEmptySession: "New Empty Session"
        case .newSessionFromTracker: "New Session from Tracker"
        case .newSessionFromRecent: "New Session from Recent Items"
        case .newSessionExistingWorker: "In an Existing Worker…"
        case .changeProject: "Change Project…"
        case .renameSession: "Rename Session"
        case .stopSession: "Stop Session"
        case .refreshCredentials: "Refresh Credentials…"
        case .commandPalette: "Command Palette"
        case .switchSession: "Switch Session…"
        case .nextSession: "Next Session"
        case .previousSession: "Previous Session"
        case .selectorSecondary: "Second Action"
        case .selectorTertiary: "Third Action"
        case .selectorActions: "Show Actions"
        case .selectorMenu: "Show Menu"
        case .changeModel: "Change Model…"
        case .changeThinking: "Change Thinking Level…"
        case .attachImages: "Attach Images…"
        case .focusImages: "Select Images"
        case .steer: "Send or Steer"
        case .followUp: "Send or Follow Up"
        case .editQueued: "Edit Last Queued Message"
        case .cancelEdit: "Cancel Editing Queued Message"
        case .scrollLineUp: "Scroll Up a Line"
        case .scrollLineDown: "Scroll Down a Line"
        case .scrollLinesUp: "Scroll Up \(Self.scrollStep) Lines"
        case .scrollLinesDown: "Scroll Down \(Self.scrollStep) Lines"
        case .scrollToBottom: "Scroll to Bottom"
        case .scrollToFirstResponse: "Scroll to First Response"
        case .scrollToLastResponse: "Scroll to Last Response"
        case .closeInspector: "Close Inspector"
        case .toggleInspectorView: "Toggle Inspector View"
        case .copyInspected: "Copy Inspected"
        }
    }

    /// The context it runs in. It can be bound there or in any context inside it, never outside.
    public var context: KeymapContext {
        switch self {
        case .newSession, .newEmptySession, .newSessionFromTracker, .newSessionFromRecent, .renameSession, .stopSession,
            .refreshCredentials, .commandPalette, .switchSession, .nextSession, .previousSession:
            .app
        case .newSessionExistingWorker, .changeProject, .selectorSecondary, .selectorTertiary, .selectorActions,
            .selectorMenu:
            .selector
        case .changeModel, .changeThinking, .attachImages, .focusImages, .steer, .followUp, .editQueued, .cancelEdit:
            .prompt
        case .scrollLineUp, .scrollLineDown, .scrollLinesUp, .scrollLinesDown, .scrollToBottom, .scrollToFirstResponse,
            .scrollToLastResponse:
            .conversation
        case .closeInspector, .toggleInspectorView, .copyInspected: .inspector
        }
    }

    /// Where it applies; elsewhere it isn't offered, bound, or shown.
    public var devices: Set<ClientDevice> {
        switch self {
        case .newSession, .newEmptySession, .newSessionFromTracker, .newSessionFromRecent, .renameSession, .stopSession,
            .refreshCredentials, .commandPalette, .switchSession, .nextSession, .previousSession,
            .newSessionExistingWorker,
            .changeProject, .selectorSecondary, .selectorTertiary, .selectorActions, .selectorMenu, .changeModel,
            .changeThinking,
            .attachImages, .focusImages, .steer, .followUp, .editQueued, .cancelEdit, .scrollLineUp, .scrollLineDown,
            .scrollLinesUp, .scrollLinesDown, .scrollToBottom, .scrollToFirstResponse, .scrollToLastResponse,
            .closeInspector, .toggleInspectorView, .copyInspected:
            Set(ClientDevice.allCases)
        }
    }

    /// Whether its key goes on to the focused view when it can't run, instead of being taken: an action bound to a key
    /// the view has its own meaning for (↑ moves the caret in a box with text; Esc ends an input method's composition, and
    /// on iOS hides the keyboard).
    public var passesThroughWhenUnavailable: Bool {
        switch self {
        case .editQueued, .cancelEdit: true
        case .newSession, .newEmptySession, .newSessionFromTracker, .newSessionFromRecent, .newSessionExistingWorker,
            .changeProject, .renameSession, .stopSession, .refreshCredentials, .commandPalette, .switchSession,
            .nextSession, .previousSession, .selectorSecondary, .selectorTertiary, .selectorActions, .selectorMenu,
            .changeModel, .changeThinking, .attachImages, .focusImages, .steer, .followUp, .scrollLineUp,
            .scrollLineDown, .scrollLinesUp, .scrollLinesDown, .scrollToBottom, .scrollToFirstResponse,
            .scrollToLastResponse, .closeInspector, .toggleInspectorView, .copyInspected:
            false
        }
    }

    /// The actions that can run with `path` as the focus path, on `device`, in list order.
    public static func available(on path: [KeymapContext], device: ClientDevice) -> [AppAction] {
        allCases.filter { $0.devices.contains(device) && path.contains($0.context) }
    }
}

extension ClientDevice {
    /// Chords the system or the app's standard menus and text editing take on this device: no binding may start
    /// with one.
    public var reservedChords: Set<KeyChord> {
        let cmd: Set<Modifier> = [.command]
        let shiftCmd: Set<Modifier> = [.shift, .command]
        let editing: [KeyChord] = [
            KeyChord(.z, cmd), KeyChord(.z, shiftCmd), KeyChord(.x, cmd), KeyChord(.c, cmd), KeyChord(.v, cmd),
            KeyChord(.a, cmd),
        ]
        switch self {
        case .mac:
            let system: [KeyChord] = [
                KeyChord(.tab, cmd), KeyChord(.grave, cmd), KeyChord(.space, cmd), KeyChord(.q, [.control, .command]),
                KeyChord(.escape, [.option, .command]), KeyChord(.digit3, shiftCmd), KeyChord(.digit4, shiftCmd),
                KeyChord(.digit5, shiftCmd), KeyChord(.left, [.control]), KeyChord(.right, [.control]),
                KeyChord(.up, [.control]), KeyChord(.down, [.control]),
            ]
            let menus: [KeyChord] = [
                KeyChord(.q, cmd), KeyChord(.h, cmd), KeyChord(.h, [.option, .command]), KeyChord(.comma, cmd),
                KeyChord(.w, cmd), KeyChord(.m, cmd), KeyChord(.f, [.control, .command]), KeyChord(.f, cmd),
                KeyChord(.g, cmd), KeyChord(.g, shiftCmd), KeyChord(.e, cmd),
            ]
            return Set(system + menus + editing)
        case .iphone, .ipad:
            let system: [KeyChord] = [
                KeyChord(.h, cmd), KeyChord(.space, cmd), KeyChord(.tab, cmd), KeyChord(.digit3, shiftCmd),
                KeyChord(.digit4, shiftCmd),
            ]
            return Set(system + editing)
        }
    }
}
