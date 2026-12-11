import PitonKit
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

extension View {
    /// Routes the window's keys through its `ActionHandler`: the keymap decides every key first (`Keymap.resolve`, via
    /// the matcher), and only keys it doesn't bind go on to the menus and the focused view. Shows the pending
    /// sequence at the bottom of the window.
    func keyDispatch(_ handler: ActionHandler) -> some View {
        modifier(KeyDispatch(handler: handler))
    }
}

private struct KeyDispatch: ViewModifier {
    @Environment(\.theme) private var theme
    let handler: ActionHandler
    @FocusedValue(\.keymapContext) private var context

    func body(content: Content) -> some View {
        content
            .onChange(of: context, initial: true) { _, context in handler.focused = context ?? .app }
            .overlay(alignment: .bottom) {
                if let pending = handler.pending {
                    Text(pending.map(KeyEquivalents.display).joined(separator: " ") + " …")
                        .font(.callout.monospaced())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(theme.overlay, in: Capsule())
                        .overlay(Capsule().stroke(theme.accent.fg.opacity(0.6), lineWidth: theme.borderWidth))
                        .padding(.bottom, 12)
                        .allowsHitTesting(false)
                }
            }
            #if os(macOS)
                .background(MacKeyMonitor(handler: handler))
            #else
                .background(TouchKeyShortcuts(handler: handler))
            #endif
    }
}

#if os(macOS)
    /// A local key-down monitor for the window it's in. It turns the key code into a chord (by position), asks the
    /// handler, and consumes the key unless the keymap doesn't bind it.
    private struct MacKeyMonitor: NSViewRepresentable {
        let handler: ActionHandler

        func makeNSView(context: Context) -> MonitorView {
            let view = MonitorView()
            view.handler = handler
            return view
        }

        func updateNSView(_ view: MonitorView, context: Context) {
            view.handler = handler
        }

        final class MonitorView: NSView {
            var handler: ActionHandler?
            private var monitor: Any?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
                guard let window else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
                    guard let self, let window, let handler = self.handler, let chord = KeyEquivalents.chord(event)
                    else { return event }
                    // The window itself, or a sheet on it (a sheet on a sheet too): a modal's Esc and ⌘W arrive in
                    // the sheet's window.
                    var owner = event.window
                    while let parent = owner?.sheetParent { owner = parent }
                    guard owner === window else { return event }
                    // Esc while an input method composes (marked text) cancels the composition, not the modal.
                    let composing = (event.window?.firstResponder as? NSTextInputClient)?.hasMarkedText() ?? false
                    let consumed = MainActor.assumeIsolated {
                        // The topmost picker (in this window): its keys, and Esc closing its menu or stepping back,
                        // before Esc and ⌘W close it. While an input method composes, its plain keys (↩ commits,
                        // Esc cancels, the arrows pick) are the composition's.
                        if !(composing && !chord.hasCommandModifier), handler.pressInPicker(chord) {
                            return true
                        }
                        // Esc and ⌘W close the topmost modal first, wherever focus is in it.
                        if ModalStack.closes(chord), !(composing && chord == KeyChord(.escape)),
                            handler.modals.closeTop()
                        {
                            return true
                        }
                        // ⌘W and ⌘C with no modal: the Inspector's, before the window and Edit menus (⌘C only with no
                        // text selected: a selection is the Edit menu's to copy). Its other keys are keymap bindings.
                        let selected = (event.window?.firstResponder as? NSTextView).map {
                            $0.selectedRanges.contains { $0.rangeValue.length > 0 }
                        }
                        if handler.pressInInspector(chord, textSelected: selected ?? false) { return true }
                        // Only the window's own keys go to the keymap; Esc while composing is the composition's.
                        guard event.window === window, !(composing && chord == KeyChord(.escape)) else { return false }
                        switch handler.press(chord) {
                        case .passThrough: return false
                        case .run, .pending, .cancelled, .off: return true
                        }
                    }
                    return consumed ? nil : event
                }
            }

            override func removeFromSuperview() {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
                super.removeFromSuperview()
            }
        }
    }
#else
    /// iOS has no key monitor. The window registers hidden shortcuts for the first chords active on the focus path
    /// that no menu item already shows; while a sequence is pending, `PendingKeyCatcher` becomes first responder and
    /// takes every key, so typing doesn't reach the composer and a key that matches nothing cancels.
    private struct TouchKeyShortcuts: View {
        let handler: ActionHandler

        var body: some View {
            ZStack {
                ForEach(chords, id: \.self) { chord in
                    Button("") { _ = handler.press(chord) }
                        .keyboardShortcut(KeyEquivalents.shortcut(chord))
                        .opacity(0)
                        .accessibilityHidden(true)
                }
                // A picker on top: its keys, and Esc and ⌘W through it (Esc closes its menu or steps back first).
                if handler.activePicker != nil {
                    ForEach(pickerChords, id: \.self) { chord in
                        Button("") { _ = handler.pressInPicker(chord) }
                            .keyboardShortcut(KeyEquivalents.shortcut(chord))
                            .opacity(0)
                            .accessibilityHidden(true)
                    }
                } else if !handler.modals.isEmpty {
                    // Esc and ⌘W close the topmost modal (an overlay in this window; a sheet has its own
                    // `.modalKeys()`).
                    ModalKeyButtons(modals: handler.modals)
                } else if handler.inspector != nil {
                    // ⌘W, as on the Mac (its other keys are keymap bindings, registered above). ⌘C stays the
                    // system's: a shortcut here would take it from a selection it can't see; the bar's copy button
                    // copies what the Inspector shows.
                    Button("") {
                        _ = handler.pressInInspector(KeyChord(.w, [.command]), textSelected: false)
                    }
                    .keyboardShortcut("w", modifiers: .command)
                    .opacity(0)
                    .accessibilityHidden(true)
                }
                if handler.pending != nil {
                    PendingKeyCatcher(handler: handler)
                        .frame(width: 0, height: 0)
                }
            }
            .allowsHitTesting(false)
        }

        /// The topmost picker's first chords (its page and selected row's), and Esc and ⌘W. A key whose action gives it
        /// back (→ and ←: the caret's while a query is typed) only while that action can run: a shortcut takes its key
        /// whatever it returns.
        private var pickerChords: [KeyChord] {
            guard let model = handler.activePicker?.model else { return [] }
            let bound = handler.keymap.active(on: model.path, kind: model.kind).filter { binding in
                guard case .action(let action) = binding.binding else { return false }
                switch action.pickerUse {
                case .none: return false
                case .move, .entry: return !action.passesThroughWhenUnavailable || model.canRun(action)
                }
            }
            .map(\.sequence.first)
            return Array(Set(bound + [KeyChord(.escape), KeyChord(.w, [.command])]))
        }

        /// The first chords of the active bindings, except those a menu item registers (`AppCommands`). A binding whose
        /// action passes its key on when it can't run (↑ to edit a queued message) is registered only while it can: a
        /// shortcut takes its key whatever it returns, so otherwise ↑ would never reach the text's caret.
        private var chords: [KeyChord] {
            guard handler.dispatching, handler.pending == nil else { return [] }
            let keymap = handler.keymap
            let path = handler.path
            let menu = Set(AppCommands.menuActions.compactMap { keymap.menuChord(for: $0, on: path) })
            var seen: Set<KeyChord> = []
            return keymap.active(on: path).filter { binding in
                guard case .action(let action) = binding.binding, action.passesThroughWhenUnavailable else {
                    return true
                }
                return handler.canRun(action, on: path)
            }.map(\.sequence.first).filter { chord in
                !menu.contains(chord) && !chord.key.isFunctionKey && seen.insert(chord).inserted
            }
        }
    }

    /// Takes first responder while a sequence is pending and hands every key press to the handler; gives focus back
    /// to whoever had it when the sequence ends.
    private struct PendingKeyCatcher: UIViewRepresentable {
        let handler: ActionHandler

        func makeUIView(context: Context) -> CatcherView {
            let view = CatcherView()
            view.handler = handler
            return view
        }

        func updateUIView(_ view: CatcherView, context: Context) {
            view.handler = handler
        }

        static func dismantleUIView(_ view: CatcherView, coordinator: ()) {
            view.restore()
        }

        final class CatcherView: UIView {
            var handler: ActionHandler?
            private weak var previous: UIResponder?

            override var canBecomeFirstResponder: Bool { true }

            override func didMoveToWindow() {
                super.didMoveToWindow()
                guard window != nil else { return }
                previous = UIResponder.current
                becomeFirstResponder()
            }

            func restore() {
                resignFirstResponder()
                previous?.becomeFirstResponder()
            }

            /// Modifier keys pressed on their own: they start the next chord, so they never cancel.
            private static let modifiers: Set<UIKeyboardHIDUsage> = [
                .keyboardLeftGUI, .keyboardRightGUI, .keyboardLeftShift, .keyboardRightShift,
                .keyboardLeftControl, .keyboardRightControl, .keyboardLeftAlt, .keyboardRightAlt,
                .keyboardCapsLock,
            ]

            override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
                guard let handler, let key = presses.first?.key else { return }
                if Self.modifiers.contains(key.keyCode) { return }
                guard let chord = KeyChord(key) else {
                    handler.cancelPending()
                    return
                }
                _ = handler.press(chord)
            }
        }
    }

    extension UIResponder {
        private static weak var found: UIResponder?

        /// The current first responder.
        static var current: UIResponder? {
            found = nil
            UIApplication.shared.sendAction(#selector(record), to: nil, from: nil, for: nil)
            return found
        }

        @objc private func record() {
            UIResponder.found = self
        }
    }

    extension KeyChord {
        /// A UIKit key press as a chord: the US key that types its unmodified character.
        @MainActor init?(_ key: UIKey) {
            var modifiers: Set<Modifier> = []
            if key.modifierFlags.contains(.control) { modifiers.insert(.control) }
            if key.modifierFlags.contains(.alternate) { modifiers.insert(.option) }
            if key.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
            if key.modifierFlags.contains(.command) { modifiers.insert(.command) }
            let named: [UIKeyboardHIDUsage: Key] = [
                .keyboardReturnOrEnter: .return, .keyboardTab: .tab, .keyboardSpacebar: .space,
                .keyboardDeleteOrBackspace: .delete, .keyboardDeleteForward: .forwardDelete,
                .keyboardEscape: .escape, .keyboardUpArrow: .up, .keyboardDownArrow: .down,
                .keyboardLeftArrow: .left, .keyboardRightArrow: .right, .keyboardHome: .home, .keyboardEnd: .end,
                .keyboardPageUp: .pageUp, .keyboardPageDown: .pageDown,
            ]
            if let found = named[key.keyCode] {
                self.init(found, modifiers)
            } else if let character = key.charactersIgnoringModifiers.first, let found = Key(usCharacter: character) {
                self.init(found, modifiers)
            } else {
                return nil
            }
        }
    }
#endif
