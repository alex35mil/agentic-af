import Foundation

/// Where bindings apply. `app` is the window; the others are views inside it, active while keyboard focus is inside
/// them. They form a tree fixed here: a new context (a diff view, a picker) is a case under the one it lives in.
public enum KeymapContext: String, CaseIterable, Sendable, Hashable {
    case app
    case sessionList = "session_list"
    case conversation
    /// The new-session flow's project picker.
    case newSessionPicker = "new_session_picker"
    /// Any selector: a search over a list with its actions (the command palette).
    case selector

    public var parent: KeymapContext? {
        switch self {
        case .app: nil
        case .sessionList, .conversation, .newSessionPicker, .selector: .app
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
        // A list without a field: plain keys (↩) are its own.
        case .newSessionPicker: false
        // Its search field has focus.
        case .selector: true
        }
    }

    /// Whether `self` is `other` or inside it.
    public func isWithin(_ other: KeymapContext) -> Bool { path.contains(other) }

    public var title: String {
        switch self {
        case .app: "Everywhere"
        case .sessionList: "Session list"
        case .conversation: "Conversation"
        case .newSessionPicker: "New session: project"
        case .selector: "Selectors"
        }
    }
}

/// Every action the apps run. Every decision about one is an exhaustive switch, so a new case needs a title, a
/// context, devices, and a handler before it compiles. Default keys live in `Keymap.defaults`, not here.
public enum AppAction: String, CaseIterable, Sendable, Hashable, Identifiable {
    case newSession = "new_session"
    /// The chosen project's default next step: its tracker, or an empty prompt.
    case newSessionContinue = "new_session_continue"
    /// An empty prompt in a new worker of the chosen project.
    case newSessionNewWorker = "new_session_new_worker"
    /// An empty prompt in the chosen project's source checkout.
    case newSessionSource = "new_session_source"
    /// A prompt in one of the chosen project's existing workers.
    case newSessionExistingWorker = "new_session_existing_worker"
    /// Everything the chosen project offers, in a menu.
    case newSessionActions = "new_session_actions"
    /// Renames the active session.
    case renameSession = "rename_session"
    /// Stops the active session: the one selected and shown.
    case stopSession = "stop_session"
    /// Picks up rotated credentials: the host clears the chosen secrets from its credential proxy's cache and restarts
    /// the sessions that use them, once they're idle.
    case refreshCredentials = "refresh_credentials"
    case commandPalette = "command_palette"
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

    public var id: Self { self }

    public var title: String {
        switch self {
        case .newSession: "New Session"
        case .newSessionContinue: "Continue"
        case .newSessionNewWorker: "Empty Prompt in a New Worker"
        case .newSessionSource: "Empty Prompt in the Source"
        case .newSessionExistingWorker: "In an Existing Worker…"
        case .newSessionActions: "Project Actions"
        case .renameSession: "Rename Session"
        case .stopSession: "Stop Session"
        case .refreshCredentials: "Refresh Credentials…"
        case .commandPalette: "Command Palette"
        case .nextSession: "Next Session"
        case .previousSession: "Previous Session"
        case .selectorSecondary: "Second Action"
        case .selectorTertiary: "Third Action"
        case .selectorActions: "Show Actions"
        case .selectorMenu: "Show Menu"
        }
    }

    /// The context it runs in. It can be bound there or in any context inside it, never outside.
    public var context: KeymapContext {
        switch self {
        case .newSession, .renameSession, .stopSession, .refreshCredentials, .commandPalette: .app
        case .nextSession, .previousSession: .sessionList
        case .newSessionContinue, .newSessionNewWorker, .newSessionSource, .newSessionExistingWorker,
            .newSessionActions:
            .newSessionPicker
        case .selectorSecondary, .selectorTertiary, .selectorActions, .selectorMenu: .selector
        }
    }

    /// Where it applies; elsewhere it isn't offered, bound, or shown.
    public var devices: Set<ClientDevice> {
        switch self {
        case .newSession, .renameSession, .stopSession, .refreshCredentials, .commandPalette, .nextSession,
            .previousSession, .newSessionContinue, .newSessionNewWorker, .newSessionSource, .newSessionExistingWorker,
            .newSessionActions, .selectorSecondary, .selectorTertiary, .selectorActions, .selectorMenu:
            Set(ClientDevice.allCases)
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
