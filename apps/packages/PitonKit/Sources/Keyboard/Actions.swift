import Foundation

/// Where bindings apply. `app` is the window; the others are views inside it, active while keyboard focus is inside
/// them. They form a tree fixed here: a new context (a diff view, a picker) is a case under the one it lives in.
public enum KeymapContext: String, CaseIterable, Sendable, Hashable {
    case app
    case sessionList = "session_list"
    case conversation

    public var parent: KeymapContext? {
        switch self {
        case .app: nil
        case .sessionList, .conversation: .app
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
        }
    }

    /// Whether `self` is `other` or inside it.
    public func isWithin(_ other: KeymapContext) -> Bool { path.contains(other) }

    public var title: String {
        switch self {
        case .app: "Everywhere"
        case .sessionList: "Session list"
        case .conversation: "Conversation"
        }
    }
}

/// Every action the apps run. Every decision about one is an exhaustive switch, so a new case needs a title, a
/// context, devices, and a handler before it compiles. Default keys live in `Keymap.defaults`, not here.
public enum AppAction: String, CaseIterable, Sendable, Hashable, Identifiable {
    case newSession = "new_session"
    /// Stops the active session: the one selected and shown.
    case stopSession = "stop_session"
    case commandPalette = "command_palette"
    case nextSession = "next_session"
    case previousSession = "previous_session"

    public var id: Self { self }

    public var title: String {
        switch self {
        case .newSession: "New Session"
        case .stopSession: "Stop Session"
        case .commandPalette: "Command Palette"
        case .nextSession: "Next Session"
        case .previousSession: "Previous Session"
        }
    }

    /// The context it runs in. It can be bound there or in any context inside it, never outside.
    public var context: KeymapContext {
        switch self {
        case .newSession, .stopSession, .commandPalette: .app
        case .nextSession, .previousSession: .sessionList
        }
    }

    /// Where it applies; elsewhere it isn't offered, bound, or shown.
    public var devices: Set<ClientDevice> {
        switch self {
        case .newSession, .stopSession, .commandPalette, .nextSession, .previousSession: Set(ClientDevice.allCases)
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
