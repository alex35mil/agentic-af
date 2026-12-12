import PitonKit
import SwiftUI

/// The app's actions in its menus: on the Mac its menu bar, on iPadOS its menu bar and the ⌘-hold overlay. Each item
/// runs the focused window's `ActionHandler` and is disabled when its action can't run. Its shortcut is the first
/// single-chord sequence the keymap runs that action with on the focused path (`Keymap.menuChord`), recomputed as focus
/// moves, so a context that turns a key off or gives it to another action changes the item there. On the Mac the
/// window's key monitor handles every bound key first, so the shortcut is a label and a click target; on iPadOS the
/// item is the only registration of its chord. New Session replaces the File menu's New Window, taking its ⌘N: the app
/// works in one main window.
public struct AppCommands: Commands {
    @FocusedValue(\.actionHandler) private var handler

    public init() {}

    /// The actions with a menu item: their chords are registered by the menus, never twice (iOS).
    static let menuActions: [AppAction] = [
        .newSession, .newSessionFromTracker, .newSessionInCurrentProject, .newSessionFromTrackerInCurrentProject,
        .renameSession, .stopSession,
        .commandPalette, .switchSession,
        .nextSession, .previousSession,
    ]

    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            item(.newSession, title: "New Session…")
            item(.newSessionFromTracker, title: "New Session from Tracker…")
            item(.newSessionInCurrentProject)
            item(.newSessionFromTrackerInCurrentProject, title: "New Session from Tracker in Current Project…")
            item(.renameSession, title: "Rename Session…")
            item(.stopSession)
        }
        CommandGroup(after: .toolbar) {
            item(.commandPalette, title: "Command Palette…")
        }
        CommandMenu("Go") {
            item(.switchSession)
            item(.nextSession)
            item(.previousSession)
        }
    }

    @ViewBuilder private func item(_ action: AppAction, title: String? = nil) -> some View {
        if action.devices.contains(ClientDevice.current) {
            Button(title ?? action.title) { handler?.perform(action) }
                .keyboardShortcut(shortcut(action))
                .disabled(!(handler?.canRun(action) ?? false))
        }
    }

    private func shortcut(_ action: AppAction) -> KeyboardShortcut? {
        guard let handler, handler.dispatching,
            let chord = handler.keymap.menuChord(for: action, on: handler.path)
        else { return nil }
        return KeyEquivalents.shortcut(chord)
    }
}
