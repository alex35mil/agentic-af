import Foundation

/// Where bindings apply. `app` is the window; the others are views inside it, active while keyboard focus is inside
/// them. They form a tree fixed here: a new context (a diff view, a picker) is a case under the one it lives in.
public enum KeymapContext: String, CaseIterable, Sendable, Hashable {
    case app
    case sessionList = "session_list"
    case conversation
    /// Any picker: a search over a list with its actions. The session picker (⌘T) is in it directly; the others have
    /// their own contexts inside it.
    case picker
    /// A prompt box with keyboard focus: a new session's, a failed first run's, a live session's (inside its
    /// conversation).
    case prompt
    /// The Inspector: the full-window view of one part of a session (a diagram). Active while it shows, wherever
    /// keyboard focus is; a later kind (code, a diff) is a context inside it that binds its keys its own way.
    case inspector
    /// The new-session flow's projects: its root, or Change Project over a step. Its rows are projects and folders.
    case projects
    /// The new-session flow's tracker step. Its rows are items, new or started (a worker is for them already).
    case tracker
    /// The new-session flow's existing workers.
    case workers
    /// The command palette.
    case commandPalette = "command_palette"

    public var parent: KeymapContext? {
        switch self {
        case .app: nil
        case .sessionList, .conversation, .picker, .inspector: .app
        // A live session's box is in its conversation; a new session's box has no conversation around it, and the
        // conversation's bindings apply to any box all the same.
        case .prompt: .conversation
        case .projects, .tracker, .workers, .commandPalette: .picker
        }
    }

    /// The kinds its rows come in, when they differ: a key there can run each kind's own action.
    public var rowKinds: [PickerRowKind] { PickerRowKind.allCases.filter { $0.context == self } }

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
        case .picker, .projects, .tracker, .workers, .commandPalette: true
        // The box's text.
        case .prompt: true
        // A diagram: nothing to type in.
        case .inspector: false
        }
    }

    /// Whether `self` is `other` or inside it.
    public func isWithin(_ other: KeymapContext) -> Bool { path.contains(other) }

    /// What a focused text field here would lose if `action` were bound to a sequence starting with `chord`, when
    /// that's refused: a key without ⌘, ⌃, or ⌥ that isn't a function key, ↩, or ⇥, where a field can have focus.
    /// Typing is never taken; a key that edits, moves (the caret, a picker's selection, folders, tabs), or dismisses
    /// may go to an action that gives it back when it can't run (↑ to edit a queued message, → to open a folder).
    public func refusal(_ chord: KeyChord, for action: AppAction) -> FieldUse? {
        guard !chord.hasCommandModifier, !chord.key.isFunctionKey, acceptsText,
            let use = chord.key.fieldUse(shifted: chord.modifiers.contains(.shift))
        else { return nil }
        switch use {
        case .types: return .types
        case .edits, .moves, .dismisses: return action.passesThroughWhenUnavailable ? nil : use
        }
    }

    public var title: String {
        switch self {
        case .app: "Everywhere"
        case .sessionList: "Session list"
        case .conversation: "Conversation"
        case .picker: "Pickers"
        case .prompt: "Prompt box"
        case .inspector: "Inspector"
        case .projects: "Projects picker"
        case .tracker: "Tracker picker"
        case .workers: "Existing workers picker"
        case .commandPalette: "Command palette"
        }
    }
}

/// What a focused text field does with a key that has no ⌘, ⌃, or ⌥: why a binding can't take it.
public enum FieldUse: Sendable, Hashable {
    /// Types a character (a letter, a digit, punctuation, Space).
    case types
    /// Edits the text (⌫, ⌦, ⇧↩'s line break).
    case edits
    /// Moves the caret, a picker's selection, its folders, or its tabs (the arrows, Home, End, Page Up and Down).
    case moves
    /// Closes or cancels (Esc).
    case dismisses
}

/// A kind of row in a picker whose rows differ: a key there can run each kind's own action (↩ chooses a project
/// and opens a folder).
public enum PickerRowKind: String, CaseIterable, Sendable, Hashable {
    case project
    case folder
    /// A tracker item no worker is for yet.
    case new
    /// A tracker item a worker is for already.
    case started

    /// The picker its rows are in.
    public var context: KeymapContext {
        switch self {
        case .project, .folder: .projects
        case .new, .started: .tracker
        }
    }

    public var title: String {
        switch self {
        case .project: "Projects"
        case .folder: "Folders"
        case .new: "New items"
        case .started: "Started items"
        }
    }
}

/// How a picker runs an action: not at all (a window, prompt, conversation, or Inspector action), one of its own
/// moves, or the selected row's (or the page menu's) entry for it.
public enum PickerUse: Sendable, Hashable {
    case none
    case move(PickerMove)
    case entry
}

/// What a picker does itself, whatever its rows.
public enum PickerMove: Sendable, Hashable {
    case showActions
    case showMenu
    case openFolder
    case closeFolder
    case selectFolder
    case nextTab
    case previousTab
}

/// Every action the apps run. Every decision about one is an exhaustive switch, so a new case needs a title, a
/// context, devices, and a handler before it compiles. Default keys live in `Keymap.defaults`, not here.
public enum AppAction: String, CaseIterable, Sendable, Hashable, Identifiable {
    /// The projects, then an empty prompt in a new worker for the one chosen.
    case newSession = "new_session"
    /// The projects, then the tracker issues of the one chosen.
    case newSessionFromTracker = "new_session_from_tracker"
    /// An empty prompt in a new worker for the project on screen, without the projects.
    case newSessionInCurrentProject = "new_session_in_current_project"
    /// The tracker issues of the project on screen, without the projects.
    case newSessionFromTrackerInCurrentProject = "new_session_from_tracker_in_current_project"
    /// In the new-session flow, the projects over the current step: another project, then on with that step.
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
    /// A picker's selected row: every action, in a menu.
    case pickerShowActions = "picker_show_actions"
    /// A picker's own menu: what it offers besides the rows (filters, other places), when it has one.
    case pickerShowMenu = "picker_show_menu"
    /// The session picker's row: shows the session, or opens the draft.
    case sessionShow = "session_show"
    /// A project row: this project, then on with what the trigger asked for (an empty prompt, its tracker issues, the
    /// step Change Project was opened over).
    case projectChoose = "project_choose"
    /// A project row: an empty prompt in a new worker.
    case projectPromptInNewWorker = "project_prompt_in_new_worker"
    /// A project row: an empty prompt in the source checkout.
    case projectPromptInSource = "project_prompt_in_source"
    /// A project row: its tracker step, to pick an issue.
    case projectPickTrackerIssue = "project_pick_tracker_issue"
    /// A project row: a prompt in one of its existing workers.
    case projectPromptInExistingWorker = "project_prompt_in_existing_worker"
    /// A project row: adds it to the favorites, or removes it.
    case projectToggleFavorite = "project_toggle_favorite"
    /// A project row in the folder tree: selects the folder it's in.
    case projectSelectParentFolder = "project_select_parent_folder"
    /// A folder row: opens or closes it.
    case folderToggle = "folder_toggle"
    /// A folder row: opens it.
    case folderOpen = "folder_open"
    /// A folder row: closes it.
    case folderClose = "folder_close"
    /// A project's or folder's path, copied.
    case copyAbsolutePath = "copy_absolute_path"
    /// The same from the home folder (`~/…`).
    case copyHomeRelativePath = "copy_home_relative_path"
    /// Its folder's name, copied.
    case copyFolderName = "copy_folder_name"
    /// A new tracker item: its session, created at once from its prompt.
    case itemStartSession = "item_start_session"
    /// A new tracker item: its prompt, opened to edit first.
    case itemEditPrompt = "item_edit_prompt"
    /// A started tracker item: its worker's latest session.
    case itemSwitchToSession = "item_switch_to_session"
    /// A started tracker item: a new session in its worker.
    case itemPromptInItsWorker = "item_prompt_in_its_worker"
    /// A tracker item's page (its issue's, pull request's, Linear item's), in the browser.
    case itemOpenPage = "item_open_page"
    /// A tracker item's page link, copied.
    case itemCopyLink = "item_copy_link"
    /// A tracker item's GitHub Project board pane, in the browser.
    case itemOpenBoardPage = "item_open_board_page"
    /// A tracker item's board pane link, copied.
    case itemCopyBoardLink = "item_copy_board_link"
    /// The tracker step's menu: an empty prompt for the project.
    case trackerPromptInNewWorker = "tracker_prompt_in_new_worker"
    /// The tracker step's next or previous tab (Priority, Recent), wrapping.
    case trackerNextTab = "tracker_next_tab"
    case trackerPreviousTab = "tracker_previous_tab"
    /// The existing workers' row: a prompt in that worker.
    case workerPromptHere = "worker_prompt_here"
    /// The command palette's row: runs its action.
    case paletteRunCommand = "palette_run_command"
    /// The prompt box's model select, opened.
    case changeModel = "change_model"
    /// The prompt box's thinking-level select, opened.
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
        case .newSessionFromTracker: "New Session from Tracker"
        case .newSessionInCurrentProject: "New Session in Current Project"
        case .newSessionFromTrackerInCurrentProject: "New Session from Tracker in Current Project"
        case .changeProject: "Change Project…"
        case .renameSession: "Rename Session"
        case .stopSession: "Stop Session"
        case .refreshCredentials: "Refresh Credentials…"
        case .commandPalette: "Command Palette"
        case .switchSession: "Switch Session…"
        case .nextSession: "Next Session"
        case .previousSession: "Previous Session"
        case .pickerShowActions: "Show Actions"
        case .pickerShowMenu: "Show Menu"
        case .sessionShow: "Show Session"
        case .projectChoose: "Choose Project"
        case .projectPromptInNewWorker: "Empty Prompt in a New Worker"
        case .projectPromptInSource: "Empty Prompt in the Source"
        case .projectPickTrackerIssue: "Pick Tracker Issue…"
        case .projectPromptInExistingWorker: "Empty Prompt in an Existing Worker…"
        case .projectToggleFavorite: "Toggle Favorite"
        case .projectSelectParentFolder: "Select Parent Folder"
        case .folderToggle: "Open or Close Folder"
        case .folderOpen: "Open Folder"
        case .folderClose: "Close Folder"
        case .copyAbsolutePath: "Copy Absolute Path"
        case .copyHomeRelativePath: "Copy Path from Home (~/…)"
        case .copyFolderName: "Copy Folder Name"
        case .itemStartSession: "Start Session"
        case .itemEditPrompt: "Edit Prompt"
        case .itemSwitchToSession: "Switch to Its Session"
        case .itemPromptInItsWorker: "Empty Prompt in Its Worker"
        case .itemOpenPage: "Open Page"
        case .itemCopyLink: "Copy Link"
        case .itemOpenBoardPage: "Open Project Board Page"
        case .itemCopyBoardLink: "Copy Project Board Link"
        case .trackerPromptInNewWorker: "Empty Prompt in a New Worker"
        case .trackerNextTab: "Next Tab"
        case .trackerPreviousTab: "Previous Tab"
        case .workerPromptHere: "Empty Prompt Here"
        case .paletteRunCommand: "Run Command"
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
        case .newSession, .newSessionInCurrentProject, .newSessionFromTracker, .newSessionFromTrackerInCurrentProject,
            .renameSession, .stopSession,
            .refreshCredentials, .commandPalette, .switchSession, .nextSession, .previousSession:
            .app
        case .changeProject, .pickerShowActions, .pickerShowMenu, .sessionShow: .picker
        case .projectChoose, .projectPromptInNewWorker, .projectPromptInSource, .projectPickTrackerIssue,
            .projectPromptInExistingWorker,
            .projectToggleFavorite, .projectSelectParentFolder, .folderToggle, .folderOpen, .folderClose,
            .copyAbsolutePath, .copyHomeRelativePath,
            .copyFolderName:
            .projects
        case .itemStartSession, .itemEditPrompt, .itemSwitchToSession, .itemPromptInItsWorker, .itemOpenPage,
            .itemCopyLink,
            .itemOpenBoardPage, .itemCopyBoardLink, .trackerPromptInNewWorker, .trackerNextTab, .trackerPreviousTab:
            .tracker
        case .workerPromptHere: .workers
        case .paletteRunCommand: .commandPalette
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
        case .newSession, .newSessionInCurrentProject, .newSessionFromTracker, .newSessionFromTrackerInCurrentProject,
            .changeProject,
            .renameSession, .stopSession, .refreshCredentials, .commandPalette, .switchSession, .nextSession,
            .previousSession, .pickerShowActions, .pickerShowMenu, .sessionShow, .projectChoose,
            .projectPromptInNewWorker,
            .projectPromptInSource, .projectPickTrackerIssue, .projectPromptInExistingWorker, .projectToggleFavorite,
            .projectSelectParentFolder,
            .folderToggle, .folderOpen, .folderClose, .copyAbsolutePath, .copyHomeRelativePath, .copyFolderName,
            .itemStartSession, .itemEditPrompt,
            .itemSwitchToSession, .itemPromptInItsWorker, .itemOpenPage, .itemCopyLink, .itemOpenBoardPage,
            .itemCopyBoardLink, .trackerPromptInNewWorker, .trackerNextTab, .trackerPreviousTab, .workerPromptHere,
            .paletteRunCommand,
            .changeModel, .changeThinking, .attachImages, .focusImages, .steer, .followUp, .editQueued, .cancelEdit,
            .scrollLineUp, .scrollLineDown, .scrollLinesUp, .scrollLinesDown, .scrollToBottom,
            .scrollToFirstResponse, .scrollToLastResponse, .closeInspector, .toggleInspectorView, .copyInspected:
            Set(ClientDevice.allCases)
        }
    }

    /// The kinds of row it acts on, in a picker whose rows come in kinds; empty for every other action (a page's own,
    /// or one outside such a picker), which a binding applies to whatever row is selected.
    public var rowKinds: [PickerRowKind] {
        switch self {
        case .projectChoose, .projectPromptInNewWorker, .projectPromptInSource, .projectPickTrackerIssue,
            .projectPromptInExistingWorker,
            .projectToggleFavorite, .projectSelectParentFolder:
            [.project]
        case .folderToggle, .folderOpen, .folderClose: [.folder]
        case .copyAbsolutePath, .copyHomeRelativePath, .copyFolderName: [.project, .folder]
        case .itemStartSession, .itemEditPrompt: [.new]
        case .itemSwitchToSession, .itemPromptInItsWorker: [.started]
        case .itemOpenPage, .itemCopyLink, .itemOpenBoardPage, .itemCopyBoardLink: [.new, .started]
        case .newSession, .newSessionInCurrentProject, .newSessionFromTracker, .newSessionFromTrackerInCurrentProject,
            .changeProject,
            .renameSession, .stopSession, .refreshCredentials, .commandPalette, .switchSession, .nextSession,
            .previousSession, .pickerShowActions, .pickerShowMenu, .sessionShow, .trackerPromptInNewWorker,
            .trackerNextTab,
            .trackerPreviousTab, .workerPromptHere, .paletteRunCommand, .changeModel, .changeThinking, .attachImages,
            .focusImages,
            .steer, .followUp, .editQueued, .cancelEdit, .scrollLineUp, .scrollLineDown, .scrollLinesUp,
            .scrollLinesDown, .scrollToBottom, .scrollToFirstResponse, .scrollToLastResponse, .closeInspector,
            .toggleInspectorView, .copyInspected:
            []
        }
    }

    /// How a picker runs it.
    public var pickerUse: PickerUse {
        switch self {
        case .pickerShowActions: .move(.showActions)
        case .pickerShowMenu: .move(.showMenu)
        case .folderOpen: .move(.openFolder)
        case .folderClose: .move(.closeFolder)
        case .projectSelectParentFolder: .move(.selectFolder)
        case .trackerNextTab: .move(.nextTab)
        case .trackerPreviousTab: .move(.previousTab)
        case .changeProject, .sessionShow, .projectChoose, .projectPromptInNewWorker, .projectPromptInSource,
            .projectPickTrackerIssue,
            .projectPromptInExistingWorker, .projectToggleFavorite, .folderToggle, .copyAbsolutePath,
            .copyHomeRelativePath,
            .copyFolderName, .itemStartSession,
            .itemEditPrompt, .itemSwitchToSession, .itemPromptInItsWorker, .itemOpenPage, .itemCopyLink,
            .itemOpenBoardPage, .itemCopyBoardLink, .trackerPromptInNewWorker, .workerPromptHere, .paletteRunCommand:
            .entry
        case .newSession, .newSessionInCurrentProject, .newSessionFromTracker, .newSessionFromTrackerInCurrentProject,
            .renameSession,
            .stopSession, .refreshCredentials, .commandPalette, .switchSession, .nextSession, .previousSession,
            .changeModel, .changeThinking, .attachImages, .focusImages, .steer, .followUp, .editQueued, .cancelEdit,
            .scrollLineUp, .scrollLineDown, .scrollLinesUp, .scrollLinesDown, .scrollToBottom,
            .scrollToFirstResponse, .scrollToLastResponse, .closeInspector, .toggleInspectorView, .copyInspected:
            .none
        }
    }

    /// Whether its key goes on to the focused view when it can't run, instead of being taken: an action bound to a key
    /// the view has its own meaning for (↑ moves the caret in a box with text; Esc ends an input method's composition, and
    /// on iOS hides the keyboard; → and ← move a picker field's caret while a query is typed).
    public var passesThroughWhenUnavailable: Bool {
        switch self {
        case .editQueued, .cancelEdit, .folderOpen, .folderClose, .projectSelectParentFolder, .trackerNextTab,
            .trackerPreviousTab:
            true
        case .newSession, .newSessionInCurrentProject, .newSessionFromTracker, .newSessionFromTrackerInCurrentProject,
            .changeProject,
            .renameSession, .stopSession, .refreshCredentials, .commandPalette, .switchSession, .nextSession,
            .previousSession, .pickerShowActions, .pickerShowMenu, .sessionShow, .projectChoose,
            .projectPromptInNewWorker,
            .projectPromptInSource, .projectPickTrackerIssue, .projectPromptInExistingWorker, .projectToggleFavorite,
            .folderToggle, .copyAbsolutePath,
            .copyHomeRelativePath, .copyFolderName, .itemStartSession, .itemEditPrompt, .itemSwitchToSession,
            .itemPromptInItsWorker,
            .itemOpenPage, .itemCopyLink, .itemOpenBoardPage, .itemCopyBoardLink, .trackerPromptInNewWorker,
            .workerPromptHere, .paletteRunCommand, .changeModel, .changeThinking, .attachImages, .focusImages, .steer,
            .followUp, .scrollLineUp, .scrollLineDown, .scrollLinesUp, .scrollLinesDown, .scrollToBottom,
            .scrollToFirstResponse, .scrollToLastResponse, .closeInspector, .toggleInspectorView, .copyInspected:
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
