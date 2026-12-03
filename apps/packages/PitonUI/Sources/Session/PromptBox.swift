import PitonKit
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// Whether a prompt box takes input. A disabled box keeps its text, dimmed, while what it sent runs (a session being
/// created); it takes no typing, sends nothing, and gives up focus.
enum PromptState: Equatable {
    case enabled
    case disabled
}

/// What a prompt box's send does: a new or failed session's first prompt, or a live session's message.
enum PromptSend {
    /// The first prompt: a new session's submit, or a failed first run's retry.
    case first((String) -> Void)
    /// A live session's message: `working` shows Steer (Follow up in its menu) and Abort instead of Send.
    case live(working: Bool, send: (SendMode, String) -> Void, abort: () -> Void)
}

/// Every session screen's prompt box: one surface with the text, which grows with its content up to the theme's line
/// count and then scrolls, above the buttons row: `leading` controls (model and thinking, and a new session's where and
/// sandbox or host) on the left, Send (or Steer and Abort) on the right. Its text is a draft the host keeps
/// (`PromptDraft`): saved after a pause in typing and when the box goes, shown on every device.
///
/// On the Mac an enabled box holds keyboard focus whenever no modal is open: it takes it as it appears and back when the
/// last modal closes, and a disabled box gives it up. iOS keeps the keyboard down until a tap.
struct PromptBox<Leading: View>: View {
    let draft: PromptDraft
    let placeholder: String
    var state: PromptState = .enabled
    let send: PromptSend
    @ViewBuilder let leading: () -> Leading
    @State private var saving: Task<Void, Never>?
    @FocusState private var focused: Bool
    @Environment(\.theme) private var theme
    @Environment(ActionHandler.self) private var actions

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s) {
            text
            HStack(spacing: theme.space.s) {
                leading()
                Spacer(minLength: theme.space.s)
                status
                buttons
            }
            .disabled(state == .disabled)
        }
        .padding(theme.space.s)
        .pitonShape(
            .m, fill: theme.raised,
            border: focused ? theme.color("field.focused.border.color") : theme.color("field.border.color"),
            borderWidth: focused ? theme.length("field.focused.border.width") : nil
        )
        .contentShape(Rectangle())
        // A click anywhere on the box (between its controls too) puts the caret in the text.
        .onTapGesture { if state == .enabled { focused = true } }
        .onDisappear { saveNow() }
        #if os(macOS)
            .onAppear { takeFocus() }
            .onChange(of: state) { takeFocus() }
            .onChange(of: actions.modals.isEmpty) { takeFocus() }
        #endif
    }

    private var text: some View {
        TextField(placeholder, text: Binding(get: { draft.text }, set: { edit($0) }), axis: .vertical)
            .lineLimit(1...Int(theme.number("prompt.lines.max")))
            .textFieldStyle(.plain)
            .font(theme.typography.content())
            .foregroundStyle(state == .enabled ? theme.text : theme.dim)
            .focused($focused)
            .disabled(state == .disabled)
            // Return on a hardware keyboard (Mac, iPad) sends; Option+Return breaks the line. The on-screen
            // keyboard's Return keeps inserting a newline.
            .onSubmit { submit(.prompt) }
            // Shift+Return also breaks the line, as in chat apps. Lock and keypad state aren't held modifiers.
            .onKeyPress(keys: [.return]) { press in
                press.modifiers.subtracting([.capsLock, .numericPad]) == .shift ? insertNewline() : .ignored
            }
            .padding(.horizontal, theme.space.xs)
            .padding(.top, theme.space.xs)
    }

    /// The draft's save problem, or that another device's text replaced it.
    @ViewBuilder private var status: some View {
        if let error = draft.error {
            Text(error).font(theme.typography.data(.caption)).foregroundStyle(theme.danger.fg).lineLimit(1)
        } else if draft.replaced {
            Text("Updated from another device").font(theme.typography.data(.caption)).foregroundStyle(theme.dim)
                .lineLimit(1)
        }
    }

    @ViewBuilder private var buttons: some View {
        let empty = draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch send {
        case .first:
            Button("Send", systemImage: "arrow.up") { submit(.prompt) }
                .buttonStyle(PitonButton(.icon))
                .disabled(empty)
        case .live(let working, _, let abort):
            if working {
                SteerButton(disabled: empty) { mode in submit(mode) }
                Button("Abort", systemImage: "stop.fill", action: abort)
                    .buttonStyle(PitonButton(.icon, role: .danger))
            } else {
                Button("Send", systemImage: "arrow.up") { submit(.prompt) }
                    .buttonStyle(PitonButton(.icon))
                    .disabled(empty)
            }
        }
    }

    #if os(macOS)
        /// An enabled box takes focus while no modal is open; a disabled one gives it up.
        private func takeFocus() {
            switch state {
            case .enabled where actions.modals.isEmpty:
                // After the modal's own focus has gone: a field that's joining the window can't take it yet.
                Task {
                    await Task.yield()
                    focused = true
                }
            case .enabled, .disabled:
                focused = false
            }
        }
    #endif

    private func edit(_ text: String) {
        draft.edit(text)
        saving?.cancel()
        let draft = draft
        saving = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await draft.commit()
        }
    }

    private func saveNow() {
        guard saving != nil else { return }
        saving?.cancel()
        saving = nil
        let draft = draft
        Task { await draft.commit() }
    }

    private func submit(_ mode: SendMode) {
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard state == .enabled, !text.isEmpty else { return }
        saving?.cancel()
        saving = nil
        switch send {
        case .first(let first): first(draft.text)
        case .live(let working, let live, _):
            // Return while the agent works steers it, as the Steer button does.
            live(working && mode == .prompt ? .steer : mode, text)
        }
    }

    /// Inserts a line break at the caret through the platform's text editing, so the caret and undo stay native.
    private func insertNewline() -> KeyPress.Result {
        #if os(macOS)
            // A field editor ends editing on a plain newline; this is the action Option+Return sends.
            NSApp.sendAction(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), to: nil, from: nil)
            return .handled
        #else
            // UIKit's text input takes the newline as typed text from the first responder.
            UIApplication.shared.sendAction(#selector(UIKeyInput.insertText(_:)), to: nil, from: "\n", for: nil)
            return .handled
        #endif
    }
}

/// Steer, with Follow up in the menu next to it: what Send is while the agent works.
private struct SteerButton: View {
    let disabled: Bool
    let send: (SendMode) -> Void
    @State private var open = false
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: theme.space.xs) {
            Button("Steer", systemImage: "arrow.turn.up.right") { send(.steer) }
                .buttonStyle(PitonButton(.icon))
                .help("Steer now")
            Button("More", systemImage: "chevron.up") { open = true }
                .buttonStyle(PitonButton(.ghost, size: .s))
                .labelStyle(.iconOnly)
                .help("Steer or follow up")
        }
        .disabled(disabled)
        .popover(isPresented: $open, arrowEdge: .top) {
            PitonMenuList(
                entries: [
                    MenuEntry(id: "steer", title: "Steer now", systemImage: "arrow.turn.up.right") { send(.steer) },
                    MenuEntry(id: "follow", title: "Follow up after", systemImage: "text.append") {
                        send(.followUp)
                    },
                ], close: { open = false }
            )
            .presentationCompactAdaptation(.popover)
        }
    }
}
