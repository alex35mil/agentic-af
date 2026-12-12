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
    /// A live session's message: `working` shows Steer (Follow up in its menu) and Abort instead of Send. `editing` is
    /// the queued message open in the box, sent back to the queue as edited. `editLast` opens the queued message closest
    /// to the box (↑ in an empty box), when there is one.
    case live(
        working: Bool, send: (SendMode, String) -> Void, abort: () -> Void, editing: QueueEditing?,
        editLast: (() -> Void)?)
}

/// A queued message open in the prompt box: shown above its text with Cancel, which leaves it as it was.
struct QueueEditing {
    let lane: Delivery
    let cancel: () -> Void
}

/// A live session's messages the host doesn't have yet, shown in its box (`UnsentTray`): Edit takes one back into the
/// box, Delete drops it.
struct UnsentMessages {
    let messages: [Store.Outgoing]
    let edit: (Store.Outgoing) -> Void
    let delete: (Store.Outgoing) -> Void

    static var none: UnsentMessages { UnsentMessages(messages: [], edit: { _ in }, delete: { _ in }) }
}

/// What a box says over the conversation, just above it.
enum BoxNote: Equatable {
    /// The host or the box refused a change (an image, the text).
    case refused(String)
    /// Another device's newer text replaced this box's.
    case replaced
}

/// A box's note: at the body size, in a card with a ✕. A refusal is outlined in the danger color.
private struct BoxNoteView: View {
    let note: BoxNote
    let close: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.space.s) {
            switch note {
            case .refused(let message):
                Image(systemName: "exclamationmark.triangle").foregroundStyle(theme.danger.fg)
                Text(message).foregroundStyle(theme.text)
            case .replaced:
                Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(theme.dim)
                Text("Updated from another device").foregroundStyle(theme.secondary)
            }
            Spacer(minLength: theme.space.s)
            Button("Close", systemImage: "xmark", action: close)
                .buttonStyle(PitonButton(.glyph, role: .quiet, size: .s))
                .labelStyle(.iconOnly)
        }
        .font(theme.typography.content(.body))
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, theme.space.m)
        .padding(.vertical, theme.space.s)
        .pitonShape(.m, fill: theme.color("menu.background"), border: border)
        .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
    }

    private var border: Color {
        switch note {
        case .refused: theme.danger.fg.opacity(0.55)
        case .replaced: theme.hairline
        }
    }
}

/// Every session screen's prompt box: one surface with its images (thumbnails, `AttachmentsRow`) and its text, which
/// grows with its content up to the theme's line count and then scrolls, above the buttons row: + (attach images), then
/// the `leading` controls (model and thinking, and a new session's where and sandbox or host) on the left, Send (or
/// Steer and Abort) on the right. Images also come by pasting (Paste with only images on the pasteboard; one that holds
/// text pastes the text) and dropping files on the box. Its text and images are a draft the host keeps (`PromptDraft`,
/// `DraftImages`): the text saved after a pause in typing and when the box goes, each image as it's added or removed, all
/// shown on every device.
///
/// On the Mac an enabled box holds keyboard focus whenever no modal is open: it takes it as it appears, back when the
/// last modal closes, and back when its window becomes key again (returning from another app), and a disabled box gives
/// it up. iOS keeps the keyboard down until a tap.
struct PromptBox<Leading: View>: View {
    let store: Store
    let draft: PromptDraft
    let images: DraftImages
    let placeholder: String
    var state: PromptState = .enabled
    let send: PromptSend
    var unsent: UnsentMessages = .none
    @ViewBuilder let leading: () -> Leading
    /// The note the user closed: hidden until another one shows.
    @State private var closedNote: BoxNote?
    @State private var saving: Task<Void, Never>?
    @FocusState private var focused: Bool
    /// The caret or selection in the text: kept while focus is away (a select's menu), and put back when it returns,
    /// so a field taking focus again doesn't select all its text.
    @State private var selection: TextSelection?
    @State private var kept: TextSelection?
    /// The images selected by keyboard (`focus_images`): while there's one, the keys are the selection's.
    @State private var imageSelection: ImageSelection?
    /// The attached images as fetched, for their thumbnails and the viewer.
    @State private var library: ImageLibrary
    @Environment(\.theme) private var theme
    @Environment(ActionHandler.self) private var actions
    @Environment(ImageViewerModel.self) private var viewer: ImageViewerModel?
    #if os(macOS)
        @Environment(\.controlActiveState) private var windowState
    #else
        /// Pasting into the text (`ImagePasteHandler`): installed on the field's text view as it takes focus. Its text
        /// view holds it weakly, so the box keeps it.
        @State private var imagePaste = ImagePasteHandler()
    #endif

    init(
        store: Store, draft: PromptDraft, images: DraftImages, placeholder: String, state: PromptState = .enabled,
        send: PromptSend, unsent: UnsentMessages = .none, @ViewBuilder leading: @escaping () -> Leading
    ) {
        self.store = store
        self.draft = draft
        self.images = images
        self.placeholder = placeholder
        self.state = state
        self.send = send
        self.unsent = unsent
        self.leading = leading
        _library = State(initialValue: ImageLibrary(store: store))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.length("prompt.gap")) {
            if !unsent.messages.isEmpty {
                UnsentTray(
                    store: store, messages: unsent.messages, edit: takesBack ? unsent.edit : nil,
                    delete: unsent.delete)
                Divider().overlay(theme.hairline)
            }
            if case .live(_, _, _, let editing?, _) = send {
                EditingBar(editing: editing)
            }
            if !images.isEmpty {
                AttachmentsRow(
                    images: images, library: library, enabled: state == .enabled, selection: imageSelection,
                    open: preview)
            }
            text
            HStack(spacing: theme.space.xs) {
                AttachButton(images: images, opening: actions.promptRequests.images)
                leading()
                Spacer(minLength: theme.space.s)
                buttons
            }
            .disabled(state == .disabled)
        }
        .padding(theme.length("prompt.padding"))
        // A neutral outline, focused or not.
        .pitonShape(.m, fill: theme.raised, border: theme.color("prompt.border.color"))
        // Over the conversation's last lines, just above the box: it moves nothing.
        .overlay(alignment: .top) { noteLayer }
        // Once it's over, the same note can show again.
        .onChange(of: note) { _, now in if now == nil { closedNote = nil } }
        .contentShape(Rectangle())
        // Its keys (⇧⌘M, ⇧⌘T, ⇧⌘A, ⇧⌘I by default) while focus is in it.
        .keymapContext(.prompt)
        // ↩ and ⌥↩ (the keymap's `steer` and `follow_up`) while focus is in it.
        .onChange(of: actions.promptRequests.send) { _, request in
            if focused { submit(request.mode) }
        }
        // ↑ in an empty box (the keymap's `edit_queued`): the queued message closest to it opens here.
        .onChange(of: actions.promptRequests.editQueued) {
            if focused, case .live(_, _, _, _, let editLast?) = send { editLast() }
        }
        // Whether ↑ opens a queued message: the keys read it before the text field sees the key.
        .onChange(of: upEdits, initial: true) { _, edits in
            if focused, actions.promptBox.editable != edits { actions.promptBox.editable = edits }
        }
        .onChange(of: focused) { _, now in
            let edits = now && upEdits
            if actions.promptBox.editable != edits { actions.promptBox.editable = edits }
            let editing = now && holdsQueued
            if actions.promptBox.editing != editing { actions.promptBox.editing = editing }
        }
        // Whether Esc cancels: a queued message is open here.
        .onChange(of: holdsQueued, initial: true) { _, holds in
            if focused, actions.promptBox.editing != holds { actions.promptBox.editing = holds }
        }
        // Esc (the keymap's `cancel_edit`) while a queued message is open here: Cancel.
        .onChange(of: actions.promptRequests.cancelEdit) {
            if focused, case .live(_, _, _, let editing?, _) = send { editing.cancel() }
        }
        // ⇧⌘I: the first image selected; the selection takes the keys until it ends.
        .onChange(of: actions.promptRequests.focusImages) {
            guard state == .enabled else { return }
            imageSelection = ImageSelection(count: images.attached.count)
            AppLogging.shared.record(
                "images.select count=\(images.attached.count) selected=\(imageSelection != nil)", category: "prompt",
                detail: .info)
        }
        // Another device removed some: the selection stays inside what's left.
        .onChange(of: images.attached.count) { _, count in
            imageSelection = imageSelection?.clamped(count: count)
        }
        #if os(macOS)
            // Only while the selection owns the keyboard: no menu or modal open, and the text (which keeps focus) not
            // left for something else.
            .background(
                ImageKeyMonitor(
                    active: imageSelection != nil && state == .enabled && actions.modals.isEmpty
                        && actions.menu == nil && focused
                ) { key in pressImages(key) })
        #endif
        // A menu or a modal over the box, or focus leaving it, ends the selection: its keys are someone else's then.
        .onChange(of: actions.modals.isEmpty) { _, empty in if !empty { endImageSelection("modal") } }
        .onChange(of: actions.menu?.id) { _, menu in if menu != nil { endImageSelection("menu") } }
        .onChange(of: focused) { _, now in if !now { endImageSelection("focus") } }
        // A click anywhere on the box (between its controls too) puts the caret in the text, and ends an image selection.
        .simultaneousGesture(
            TapGesture().onEnded {
                endImageSelection("click")
                // On the Mac the text always has focus anyway; so does it on iOS with a hardware keyboard. Touch-only,
                // a tap on a control (+, a select) isn't a tap on the text: raising the on-screen keyboard there would
                // push the box up while the control's menu opens.
                #if os(macOS)
                    if state == .enabled { focused = true }
                #else
                    switch HardwareKeyboard.shared.state {
                    case .connected: if state == .enabled { focused = true }
                    case .absent: break
                    }
                #endif
            }
        )
        // Image files dropped on the box are attached.
        .dropDestination(for: URL.self) { urls, _ in
            guard state == .enabled else { return false }
            let files = urls.compactMap(AttachableImages.read(url:))
            guard !files.isEmpty else { return false }
            Task { await images.add(files) }
            return true
        }
        .onDisappear { saveNow() }
        #if os(macOS)
            // The caret while the text has focus: what's put back when it returns. (Losing focus clears `selection`.)
            // Kept once the field still has focus a moment later: as it loses focus to a click elsewhere, AppKit first
            // reports a caret at the start while the field still counts as focused (checked in a probe), and keeping
            // that put the caret at the start when focus came back.
            .onChange(of: selection) { _, now in
                guard focused, let now else { return }
                Task {
                    await Task.yield()
                    if focused { kept = now }
                }
            }
            .onAppear { takeFocus() }
            .onChange(of: state) { takeFocus() }
            .onChange(of: actions.modals.isEmpty) { takeFocus() }
            // The Inspector takes the window: the box gives up focus, so typing never reaches it hidden, and takes it
            // back when the Inspector closes.
            .onChange(of: actions.inspector == nil) { takeFocus() }
            // Back in the window (from another app or window): whatever took the first responder while it was away (the
            // window itself, the hosting view), the box takes focus again. Not over an open menu, and not from another
            // field being edited (a question's pattern), which keeps its focus.
            .onChange(of: windowState) { _, now in
                switch now {
                case .key:
                    guard actions.menu == nil, !otherFieldEditing else { return }
                    if !focused, state == .enabled, actions.modals.isEmpty {
                        let holder = NSApp.keyWindow?.firstResponder.map { "\(type(of: $0))" } ?? "none"
                        AppLogging.shared.record(
                            "focus.window_key retake from=\(holder)", category: "prompt", detail: .info)
                    }
                    takeFocus()
                case .active, .inactive: break
                @unknown default: break
                }
            }
            // The session list refuses focus on clicks (`ListRefusesFocus`); if it gets it anyway (its table not found),
            // the box takes it back. Questions' fields and menus elsewhere keep theirs.
            .onChange(of: actions.focused) { _, context in
                switch context {
                case .sessionList: takeFocus()
                case .app, .conversation, .prompt, .picker, .inspector, .projects, .tracker, .workers, .commandPalette:
                    break
                }
            }
        #endif
    }

    private func endImageSelection(_ why: String) {
        guard imageSelection != nil else { return }
        imageSelection = nil
        AppLogging.shared.record("images.end reason=\(why)", category: "prompt", detail: .info)
    }

    /// A key while images are selected: it moves, extends, selects all, removes, previews, or ends the selection.
    private func pressImages(_ key: ImageKey) -> Bool {
        guard let current = imageSelection else { return false }
        let attached = images.attached
        let outcome = current.press(key, count: attached.count)
        imageSelection = outcome.selection
        AppLogging.shared.record(
            "images.key \(key) range=\(current.range) -> \(outcome.selection.map { "\($0.range)" } ?? "none") "
                + "action=\(outcome.action.map { "\($0)" } ?? "none") count=\(attached.count)",
            category: "prompt", detail: .info)
        switch outcome.action {
        case .remove(let range)?:
            let removed = range.filter(attached.indices.contains).map { attached[$0] }
            Task { await images.remove(removed) }
        case .preview(let index)?:
            preview(index)
        case nil:
            break
        }
        return outcome.handled
    }

    /// Opens the viewer on the attached images, at `index`: a click on a thumbnail, or Space on the selection.
    private func preview(_ index: Int) {
        let sources = images.attached.map { ImageSource.draft(key: images.key, image: $0.id) }
        viewer?.open(sources, at: index, library: library)
    }

    private var text: some View {
        TextField(
            placeholder, text: Binding(get: { draft.text }, set: { edit($0) }),
            selection: Binding(get: { selection }, set: { if ownSelection($0) { selection = $0 } }), axis: .vertical
        )
        .lineLimit(1...Int(theme.number("prompt.lines.max")))
        // Past its line limit, the trackpad and the mouse wheel scroll the text, not the conversation.
        .scrollsOverflow()
        .textFieldStyle(.plain)
        .font(theme.typography.content())
        .foregroundStyle(state == .enabled ? theme.text : theme.dim)
        .focused($focused)
        .disabled(state == .disabled)
        // Return on a hardware keyboard (Mac, iPad) sends: the keymap's `steer` (↩) and `follow_up` (⌥↩) take it first
        // (`promptRequests.send`); this is the field's own submit, for a Return no binding took. The on-screen keyboard's
        // Return keeps inserting a newline.
        .onSubmit { submit(.steer) }
        // Shift+Return also breaks the line, as in chat apps. Lock and keypad state aren't held modifiers.
        .onKeyPress(keys: [.return]) { press in
            press.modifiers.subtracting([.capsLock, .numericPad]) == .shift ? insertNewline() : .ignored
        }
        // Paste with only an image on the pasteboard attaches it; a pasteboard with text pastes the text into the field.
        // On the Mac ⌘V is the Edit menu's key equivalent, which never reaches a key handler: a window key monitor sees
        // it first (`ImagePasteMonitor`), while the box has focus. On iOS every Paste (the edit menu's, ⌘V, the
        // keyboard's suggestion) goes to the field's text view, which takes only text: the paste handler takes images
        // out (`ImagePasteHandler`), installed on that view once it has focus.
        #if os(macOS)
            .background(
                ImagePasteMonitor(active: focused && state == .enabled) { pasted in
                    Task { await images.add(pasted) }
                })
        #else
            .onChange(of: focused) { _, now in
                guard now else { return }
                Task {
                    // The field is the first responder by the next turn.
                    guard focused, let view = UIResponder.current as? UITextView else { return }
                    imagePaste.paste = { [images] pasted in Task { await images.add(pasted) } }
                    imagePaste.install(on: view)
                }
            }
            .onChange(of: state, initial: true) { _, now in imagePaste.enabled = now == .enabled }
        #endif
        // In line with the controls' text below it; off the box's top edge as before when it's first.
        .padding(.horizontal, theme.space.xs)
        .padding(.top, images.isEmpty ? theme.space.xs : 0)
    }

    /// What the box has to say: an image change that didn't happen, the host's refusal of the text, or that another
    /// device's text replaced it. A text save lost with the connection isn't one: the store sends it again.
    private var note: BoxNote? {
        if let problem = images.problem { return .refused(problem.description) }
        if let refusal = draft.refusal { return .refused(refusal.message) }
        if draft.replaced { return .replaced }
        return nil
    }

    /// The note, floating just above the box until closed (or, for another device's text, for the theme's toast
    /// duration); a new note shows again.
    @ViewBuilder private var noteLayer: some View {
        if let note, note != closedNote {
            // The guide's closure is Sendable: it takes the gap as a value, not the main actor's theme.
            let gap = theme.space.s
            BoxNoteView(note: note) { closedNote = note }
                .alignmentGuide(VerticalAlignment.top) { dimensions in dimensions[VerticalAlignment.bottom] + gap }
                .transition(.opacity)
                .task(id: note) {
                    switch note {
                    case .refused: return
                    case .replaced:
                        try? await Task.sleep(for: .seconds(theme.number("toast.duration")))
                        if !Task.isCancelled { closedNote = note }
                    }
                }
        }
    }

    /// An unsent message can come back into the box (Edit) only while it holds nothing that it would replace.
    private var takesBack: Bool {
        guard state == .enabled, draft.text.isEmpty, images.isEmpty else { return false }
        switch send {
        case .live(_, _, _, nil, _): return true
        case .live, .first: return false
        }
    }

    /// ↑ opens the queued message closest to the box: the box is empty (no text, no images) and one can be edited.
    private var upEdits: Bool {
        guard state == .enabled, draft.text.isEmpty, images.isEmpty else { return false }
        switch send {
        case .live(_, _, _, nil, _?): return true
        case .live, .first: return false
        }
    }

    /// A queued message is open in the box.
    private var holdsQueued: Bool {
        if case .live(_, _, _, _?, _) = send { return true }
        return false
    }

    /// Nothing to send yet. A live session's message waits in the store's queue behind the box's images still on their
    /// way, so they count. A first prompt (a new session, a failed run's retry) is made from the host's draft at once,
    /// so it waits until they're there. A queued message open in the box always sends: sent empty, the core removes it
    /// from the queue.
    private var empty: Bool {
        switch send {
        case .live(_, _, _, _?, _): return false
        case .live: break
        case .first: if !images.waiting.isEmpty { return true }
        }
        return draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && images.isEmpty
    }

    @ViewBuilder private var buttons: some View {
        switch send {
        case .first:
            Button("Send", systemImage: "arrow.up") { submit(.prompt) }
                .buttonStyle(PromptControl(kind: .icon, primary: true))
                .disabled(empty)
        case .live(let working, _, let abort, _, _):
            if working {
                Button("Abort", systemImage: "stop.fill", action: abort)
                    .buttonStyle(PromptControl(kind: .icon, role: .danger))
                    .help("Abort")
                SteerButton(disabled: empty) { mode in submit(mode) }
            } else {
                Button("Send", systemImage: "arrow.up") { submit(.prompt) }
                    .buttonStyle(PromptControl(kind: .icon, primary: true))
                    .disabled(empty)
            }
        }
    }

    /// Whether `value` is the box's own caret. On the Mac a vertical field takes any text view's selection change in the
    /// window as its own (checked in a probe): a message's text view, which reports one each time its text is set (as the
    /// conversation scrolls), moved the box's caret to that message's location. So a selection is kept only when it's
    /// the field editor's, the first responder's. None (focus leaving) is always kept.
    private func ownSelection(_ value: TextSelection?) -> Bool {
        #if os(macOS)
            guard let value else { return true }
            guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isFieldEditor,
                case .selection(let range) = value.indices
            else { return false }
            // Against the editor's own text, not the draft's: as a letter is typed, the caret comes before the draft has
            // the letter (the first letter typed landed after the caret). A range past the editor's text is another
            // text's (a message's): converting it would trap (it crashed opening a session), so it's turned down first.
            let text = editor.string
            guard range.upperBound <= text.endIndex,
                let lower = String.Index(range.lowerBound, within: text.utf16),
                let upper = String.Index(range.upperBound, within: text.utf16)
            else { return false }
            return NSRange(lower..<upper, in: text) == editor.selectedRange()
        #else
            return true
        #endif
    }

    #if os(macOS)
        /// Whether another text field in the key window is being edited: its field editor is the first responder while
        /// this box doesn't have focus.
        private var otherFieldEditing: Bool {
            guard !focused, let editor = NSApp.keyWindow?.firstResponder as? NSTextView else { return false }
            return editor.isEditable
        }

        /// An enabled box takes focus while no modal or Inspector is open; a disabled one, or one under the Inspector,
        /// gives it up.
        private func takeFocus() {
            switch state {
            case .enabled where actions.modals.isEmpty && actions.inspector == nil:
                // After the modal's own focus has gone: a field that's joining the window can't take it yet.
                let caret = kept
                Task {
                    await Task.yield()
                    focused = true
                    // Taking focus selects all the text: the caret goes back where it was (at the end the first time).
                    await Task.yield()
                    selection = caret ?? TextSelection(insertionPoint: draft.text.endIndex)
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

    /// Sends the box: while the agent works as `mode` (a steer or a follow-up); when it's idle, as a message.
    private func submit(_ mode: SendMode) {
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard state == .enabled, !empty else { return }
        saving?.cancel()
        saving = nil
        switch send {
        case .first(let first): first(draft.text)
        case .live(let working, let live, _, _, _): live(working ? mode : .prompt, text)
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

/// Steer, with Follow up in its menu: one solid button with two sides, the symbol on the left (steers now) and a caret on
/// the right (the menu: Steer now, Follow up after), a rule between them. What Send is while the agent works.
private struct SteerButton: View {
    let disabled: Bool
    let send: (SendMode) -> Void
    @State private var frame: CGRect = .zero
    @Environment(\.theme) private var theme
    @Environment(ActionHandler.self) private var actions

    var body: some View {
        let height = theme.length("prompt.control.height")
        let colors = PromptControlColors(theme: theme, primary: true, role: nil, enabled: !disabled)
        HStack(spacing: 0) {
            Button("Steer", systemImage: "arrow.turn.up.right") { send(.steer) }
                .labelStyle(.iconOnly)
                .frame(width: height, height: height)
                .contentShape(Rectangle())
                .help("Steer now")
            Rectangle()
                .fill(colors.foreground.opacity(0.35))
                .frame(width: theme.borderWidth, height: height * 0.55)
            Button("More", systemImage: "chevron.down") { openMenu() }
                .labelStyle(.iconOnly)
                .font(.system(size: theme.typography.points(.caption) * 0.8, weight: .semibold))
                .frame(width: height * 0.75, height: height)
                .contentShape(Rectangle())
                .help("Steer or follow up")
        }
        .buttonStyle(.plain)
        .font(theme.typography.content(.footnote))
        .foregroundStyle(colors.foreground)
        .background(colors.background, in: PitonShape(.s, in: theme))
        .disabled(disabled)
        .onGeometryChange(for: CGRect.self) {
            $0.frame(in: .global)
        } action: {
            frame = $0
        }
    }

    private func openMenu() {
        let list = PitonMenuList(
            entries: [
                MenuEntry(id: "steer", title: "Steer now", systemImage: "arrow.turn.up.right") { send(.steer) },
                MenuEntry(id: "follow", title: "Follow up after", systemImage: "text.append") { send(.followUp) },
            ], close: { actions.menu = nil })
        actions.menu = WindowMenu(anchor: frame, content: AnyView(list))
    }
}

/// Above an edited queued message's text: what it is (it isn't sent while it's here, nor what's after it in its lane),
/// and Cancel. Sending the box (↩ or ⌥↩) saves it in its place and lane.
private struct EditingBar: View {
    let editing: QueueEditing
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: theme.space.s) {
            Image(systemName: "pencil").foregroundStyle(theme.dim)
            Text(editing.lane == .steer ? "Editing a queued steer" : "Editing a queued follow-up")
                .font(theme.typography.data(.caption))
                .foregroundStyle(theme.secondary)
                .lineLimit(1)
            Spacer(minLength: theme.space.s)
            Button("Cancel", action: editing.cancel)
                .buttonStyle(PitonButton(.ghost, role: .quiet, size: .s))
                .help("Leave the queued message as it was")
        }
    }
}
