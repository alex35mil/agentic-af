import PitonKit
import SwiftUI

#if os(macOS)
    import AppKit
#endif

/// The Keyboard settings section: each action on this device with every shortcut it has, grouped by the context it
/// runs in. Each shortcut is a field: click it and press the new keys to replace it, × (or ⌫ while recording) to
/// remove it; the empty field after them adds one; ↺ puts the action back to its defaults. Edits go to the host's
/// `config.client.toml` (`[[keyboard.shortcuts]]`), in the block Settings writes for a context and the "Applies to"
/// devices (the daemon finds or appends it), leaving the user's other blocks alone. A new shortcut is checked for every
/// device the block covers.
public struct KeyboardSettings: View {
    @Environment(\.theme) private var theme
    let store: Store
    /// The devices edits apply to: nil, every device; else a device section covering this one.
    @State private var target: BlockDevice?
    @State private var recording: Recording?
    @State private var problem: (action: AppAction, message: String)?

    /// A field being recorded: a new shortcut for `action` in `context`, replacing `replacing` when set.
    struct Recording: Equatable {
        let action: AppAction
        let context: KeymapContext
        let replacing: ActiveBinding?
        var chords: [KeyChord] = []
        /// Bumped by each key, so only the last key's pause commits.
        var generation = 0

        /// Which field it is.
        var field: Field { Field(action: action, context: context, sequence: replacing?.sequence) }
    }

    /// One field of a row: an existing shortcut (its sequence) or the empty one that adds.
    struct Field: Hashable {
        let action: AppAction
        let context: KeymapContext
        let sequence: KeySequence?
    }

    /// How long recording waits after a key for the next one of a sequence before saving.
    static let sequencePause: Duration = .milliseconds(900)

    public init(store: Store) {
        self.store = store
    }

    public var body: some View {
        let keymap = store.keymap
        PitonForm {
            Section {
                Picker("Applies to", selection: $target) {
                    Text("Every device").tag(BlockDevice?.none)
                    ForEach(store.device.sections.compactMap(BlockDevice.init(section:)), id: \.self) { device in
                        Text(Self.title(device)).tag(BlockDevice?.some(device))
                    }
                }
            } footer: {
                Text(
                    "Shortcuts are kept by the host, for the devices this names. Your own blocks in the file stay as written."
                )
            }
            if !keymap.unknown.isEmpty {
                Section {
                    Text("Not used by this version: " + keymap.unknown.joined(separator: ", "))
                        .foregroundStyle(theme.warning.fg)
                }
            }
            ForEach(KeymapContext.allCases, id: \.self) { context in
                let actions = AppAction.allCases.filter { $0.context == context && $0.devices.contains(store.device) }
                if !actions.isEmpty {
                    Section(context.title) {
                        ForEach(actions) { action in row(action, keymap) }
                    }
                }
            }
        }
        .navigationTitle("Keyboard")
        // An edit goes to the host: it needs the connection.
        .disabled(store.link != .connected)
        .onChange(of: store.link) { stopRecording() }
        .onDisappear { stopRecording() }
        .background {
            if recording != nil {
                ChordRecorder(take: take, cancel: { commitOrCancel(keymap) })
            }
        }
    }

    // MARK: Rows

    @ViewBuilder private func row(_ action: AppAction, _ keymap: Keymap) -> some View {
        let shortcuts = shortcuts(for: action, keymap)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(action.title)
                    if let note = note(action, keymap) {
                        Text(note).font(.caption).foregroundStyle(theme.secondary)
                    }
                }
                Spacer()
                Button("Reset to Default", systemImage: "arrow.counterclockwise") { reset(action, keymap) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Reset to default")
                    .disabled(!canReset(action, keymap))
            }
            FlowFields {
                ForEach(shortcuts, id: \.self) { shortcut in
                    field(
                        Field(action: action, context: shortcut.binding.context, sequence: shortcut.binding.sequence),
                        shortcut: shortcut, keymap: keymap)
                }
                addField(action, keymap)
            }
            if let problem, problem.action == action {
                Text(problem.message).font(.caption).foregroundStyle(theme.danger.fg)
            }
        }
    }

    /// One shortcut as a field: click to record its replacement, × to remove it.
    @ViewBuilder private func field(_ field: Field, shortcut: Shortcut, keymap: Keymap) -> some View {
        let active = recording?.field == field
        ShortcutField(
            text: active ? recordingText : KeyEquivalents.display(shortcut.binding.sequence),
            detail: shortcut.binding.context != field.action.context ? shortcut.binding.context.title : nil,
            warning: shortcut.issue,
            recording: active,
            record: {
                startRecording(
                    Recording(action: field.action, context: field.context, replacing: shortcut.binding))
            },
            clear: { remove(shortcut.binding, keymap) })
    }

    /// The empty field after an action's shortcuts: click to record a new one. Its menu adds one in a context inside
    /// the action's ("In Session list").
    @ViewBuilder private func addField(_ action: AppAction, _ keymap: Keymap) -> some View {
        let deeper = action.context.descendantsAndSelf.filter { $0 != action.context }
        let active = recording.map { $0.action == action && $0.replacing == nil } ?? false
        HStack(spacing: 4) {
            ShortcutField(
                text: active ? recordingText : "Add shortcut", detail: active ? recording?.context.title : nil,
                warning: nil, recording: active, placeholder: !active,
                record: { startRecording(Recording(action: action, context: action.context, replacing: nil)) },
                clear: nil)
            if !deeper.isEmpty && !active {
                Menu {
                    ForEach(deeper, id: \.self) { context in
                        Button("Add in \(context.title)") {
                            startRecording(Recording(action: action, context: context, replacing: nil))
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                }
                .menuIndicator(.hidden)
                .buttonStyle(.borderless)
                .fixedSize()
                .help("Add a shortcut that works only in part of the window")
            }
        }
    }

    private var recordingText: String {
        guard let recording, !recording.chords.isEmpty else { return "Type shortcut…" }
        return recording.chords.map(KeyEquivalents.display).joined(separator: " ") + " …"
    }

    /// One shortcut of an action as a row shows it.
    struct Shortcut: Hashable {
        let binding: ActiveBinding
        let issue: String?
    }

    /// Every sequence that runs `action` in its context or a context inside it, on this device, with what's wrong.
    private func shortcuts(for action: AppAction, _ keymap: Keymap) -> [Shortcut] {
        var seen: Set<KeySequence> = []
        var out: [Shortcut] = []
        for context in action.context.descendantsAndSelf {
            for entry in keymap.resolved(on: context.path) where entry.binding.binding == .action(action) {
                guard entry.binding.context == context, seen.insert(entry.binding.sequence).inserted else { continue }
                out.append(Shortcut(binding: entry.binding, issue: entry.issues.first.map(Self.describe)))
            }
        }
        return out
    }

    /// The entries Reset removes: in the blocks Settings writes for the action's contexts and the "Applies to" devices,
    /// the action's bindings and the `false`s for its default sequences.
    private func resetChanges(_ action: AppAction, _ keymap: Keymap) -> [(KeymapContext, [KeymapChange])] {
        let defaults = defaults(of: action)
        return action.context.descendantsAndSelf.compactMap { context in
            guard let index = keymap.targetBlock(context, target),
                let block = keymap.layers.first(where: { $0.1 == .file(index) })?.0
            else { return nil }
            let changes = block.bindings.filter { sequence, binding in
                binding == .action(action) || (binding == .off && defaults.contains(sequence))
            }.map { KeymapChange($0.0, nil) }
            return changes.isEmpty ? nil : (context, changes)
        }
    }

    private func canReset(_ action: AppAction, _ keymap: Keymap) -> Bool { !resetChanges(action, keymap).isEmpty }

    /// Whether blocks Settings doesn't write to (another device's, an `override` block, or an earlier one) also
    /// change this action, which Reset leaves.
    private func note(_ action: AppAction, _ keymap: Keymap) -> String? {
        let defaults = defaults(of: action)
        let targets = Set(action.context.descendantsAndSelf.compactMap { keymap.targetBlock($0, target) })
        let elsewhere = keymap.layers.contains { block, source in
            guard case .file(let index) = source, !targets.contains(index) else { return false }
            return block.bindings.contains { sequence, binding in
                binding == .action(action) || (binding == .off && defaults.contains(sequence))
            }
        }
        return elsewhere ? "Also changed by other blocks in your file, which Reset leaves" : nil
    }

    private func defaults(of action: AppAction) -> Set<KeySequence> {
        Set(Keymap.defaults.flatMap(\.bindings).filter { $0.1 == .action(action) }.map(\.0))
    }

    static func describe(_ issue: KeymapIssue) -> String {
        switch issue {
        case .outsideContext: "Not bound: it can't run there"
        case .reserved: "Not bound: the system uses it"
        case .plainKey: "Not bound: it needs ⌘, ⌃, or ⌥ here"
        case .prefixClash(let other): "Not bound: clashes with \(KeyEquivalents.display(other))"
        case .unmarkedOverride(let other): "Takes it from \(other.title) (add override = true to silence)"
        }
    }

    // MARK: Recording

    private func startRecording(_ new: Recording) {
        problem = nil
        recording = new
        ShortcutRecorder.shared.isRecording = true
    }

    private func stopRecording() {
        recording = nil
        ShortcutRecorder.shared.isRecording = false
    }

    /// A key while a field records. Plain Esc cancels; plain ⌫ on an existing shortcut removes it; anything else is the
    /// next chord, saved after a pause unless another key follows (a sequence).
    private func take(_ chord: KeyChord) {
        guard var current = recording else { return }
        let keymap = store.keymap
        if current.chords.isEmpty {
            switch chord {
            case KeyChord(.escape):
                stopRecording()
                return
            case KeyChord(.delete):
                stopRecording()
                if let old = current.replacing { remove(old, keymap) }
                return
            default: break
            }
        }
        current.chords.append(chord)
        current.generation += 1
        recording = current
        let generation = current.generation
        Task {
            try? await Task.sleep(for: Self.sequencePause)
            guard recording?.generation == generation, let pending = recording else { return }
            save(pending, store.keymap)
        }
    }

    /// The field lost focus (another window, a click elsewhere): save what was typed, and stop either way, so the
    /// app's shortcuts never stay suspended.
    private func commitOrCancel(_ keymap: Keymap) {
        guard let pending = recording else { return }
        if pending.chords.isEmpty { stopRecording() } else { save(pending, keymap, retry: false) }
    }

    /// Saves a recorded shortcut, replacing the field's old one, when every device the target covers allows it; else
    /// says why and, with `retry`, keeps recording so the next keys try again (without, it stops).
    private func save(_ pending: Recording, _ keymap: Keymap, retry: Bool = true) {
        let sequence = KeySequence(pending.chords)
        let action = pending.action
        let refusal: String? =
            switch keymap.check(sequence, for: action, in: pending.context, device: target) {
            case .ok: nil
            case .conflict(let other, let context, let device):
                "\(KeyEquivalents.display(sequence)) is \(other.title)'s (\(context.title)) on \(Self.name(device)). Remove it there first."
            case .reserved(let device):
                "\(KeyEquivalents.display(sequence)) is taken by the system on \(Self.name(device))."
            case .plainKey: "Start with ⌘, ⌃, or ⌥: here a plain key would type into the text field."
            case .outsideContext: "\(action.title) can't run in \(pending.context.title)."
            }
        if let refusal {
            problem = (action, refusal)
            if retry {
                recording = Recording(action: action, context: pending.context, replacing: pending.replacing)
            } else {
                stopRecording()
            }
            return
        }
        stopRecording()
        if pending.replacing?.sequence == sequence { return }
        var edits: [(context: KeymapContext, device: BlockDevice?, newBlock: Bool, changes: [KeymapChange])] = []
        if let old = pending.replacing {
            let removal = keymap.removal(of: old, applyingTo: target)
            edits.append((removal.context, removal.device, removal.appendBlock, [removal.change]))
        }
        let add = KeymapChange(sequence, .action(action))
        // One write when the removal and the new shortcut go to the same block.
        if let first = edits.first, first.context == pending.context, first.device == target, !first.newBlock {
            edits[0].changes.append(add)
        } else {
            edits.append((pending.context, target, false, [add]))
        }
        run(action, edits)
    }

    // MARK: Writes

    /// Removes a shortcut (`Keymap.removal`): deleted from Settings' own block, else turned off where `false` wins.
    private func remove(_ binding: ActiveBinding, _ keymap: Keymap) {
        let removal = keymap.removal(of: binding, applyingTo: target)
        if case .action(let action) = binding.binding {
            edit(
                action, context: removal.context, device: removal.device, newBlock: removal.appendBlock,
                [removal.change])
        }
    }

    /// Back to the defaults (`resetChanges`). Other blocks stay.
    private func reset(_ action: AppAction, _ keymap: Keymap) {
        stopRecording()
        run(action, resetChanges(action, keymap).map { ($0.0, target, false, $0.1) })
    }

    private func edit(
        _ action: AppAction, context: KeymapContext, device: BlockDevice?, newBlock: Bool = false,
        _ changes: [KeymapChange]
    ) {
        run(action, [(context, device, newBlock, changes)])
    }

    /// Sends the writes in order; stops at the first that fails and says why.
    private func run(
        _ action: AppAction,
        _ edits: [(context: KeymapContext, device: BlockDevice?, newBlock: Bool, changes: [KeymapChange])]
    ) {
        problem = nil
        Task {
            for edit in edits {
                let saved = await store.editKeyboard(
                    context: edit.context, device: edit.device, newBlock: edit.newBlock, changes: edit.changes)
                if !saved {
                    problem = (action, store.lastError ?? "Couldn't save the change.")
                    return
                }
            }
        }
    }

    static func title(_ device: BlockDevice) -> String {
        switch device {
        case .mac: "Every Mac"
        case .mobile: "iPhone and iPad"
        case .iphone: "Every iPhone"
        case .ipad: "Every iPad"
        }
    }

    static func name(_ device: ClientDevice) -> String {
        switch device {
        case .mac: "the Mac"
        case .iphone: "iPhone"
        case .ipad: "iPad"
        }
    }
}

extension KeymapContext {
    /// This context and every one inside it.
    var descendantsAndSelf: [KeymapContext] { Self.allCases.filter { $0.isWithin(self) } }
}

/// One shortcut as a field, like System Settings' recorder: its keys in a rounded box, highlighted while it records,
/// with × to clear it. The empty one is a placeholder ("Add shortcut").
private struct ShortcutField: View {
    @Environment(\.theme) private var theme
    let text: String
    /// The context, when it's narrower than the action's.
    let detail: String?
    let warning: String?
    let recording: Bool
    var placeholder = false
    let record: () -> Void
    let clear: (() -> Void)?

    var body: some View {
        HStack(spacing: 6) {
            Button(action: record) {
                HStack(spacing: 6) {
                    Text(text)
                        .font(.callout.monospaced())
                        .foregroundStyle(placeholder ? theme.dim : recording ? theme.accent.fg : theme.text)
                    if let detail {
                        Text(detail).font(.caption).foregroundStyle(theme.secondary)
                    }
                    if let warning, !recording {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(theme.warning.fg).help(warning)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(minWidth: 90, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(theme.raised))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(
                            recording ? theme.accent.fg : theme.hairline,
                            style: StrokeStyle(lineWidth: 1, dash: placeholder ? [3] : []))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(recording ? "Type the new keys; Esc cancels, ⌫ removes" : "Click, then type the new keys")
            if let clear, !recording {
                Button("Remove", systemImage: "xmark.circle.fill", action: clear)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(theme.secondary)
                    .help("Remove this shortcut")
            }
        }
    }
}

/// A row's fields, left to right, wrapping to the next line when they don't fit.
private struct FlowFields: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var items: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = [Row()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let extra =
                rows[rows.count - 1].items.isEmpty ? size.width : rows[rows.count - 1].width + spacing + size.width
            if extra > width, !rows[rows.count - 1].items.isEmpty {
                rows.append(Row())
            }
            var row = rows[rows.count - 1]
            row.width = row.items.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.items.append(index)
            rows[rows.count - 1] = row
        }
        return rows
    }
}

/// Takes each chord pressed in its own window, and cancels when that window or the recorder loses focus. On the Mac a
/// local event monitor sees the key before the menus and the window's key monitor, so any chord, ⌘W included, is
/// recorded instead of acting; on iOS a focused view takes the presses (the app's shortcuts are suspended meanwhile).
private struct ChordRecorder: View {
    let take: (KeyChord) -> Void
    let cancel: () -> Void
    #if os(macOS)
        @State private var monitor: Any?
        @State private var resign: NSObjectProtocol?
        @State private var window: NSWindow?
    #else
        @FocusState private var focused: Bool
    #endif

    var body: some View {
        #if os(macOS)
            WindowReader { window = $0 }
                .onChange(of: window) { _, window in start(in: window) }
                .onDisappear { stop() }
        #else
            Color.clear
                .focusable()
                .focused($focused)
                .onAppear { focused = true }
                .onChange(of: focused) { _, focused in
                    if !focused { cancel() }
                }
                .onKeyPress { press in
                    guard let chord = KeyChord(press) else { return .ignored }
                    take(chord)
                    return .handled
                }
        #endif
    }

    #if os(macOS)
        private func start(in window: NSWindow?) {
            stop()
            guard let window else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                // Keys typed in another window are theirs.
                guard event.window === window, let chord = KeyEquivalents.chord(event) else { return event }
                take(chord)
                return nil
            }
            resign = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { _ in
                MainActor.assumeIsolated { cancel() }
            }
        }

        private func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let resign { NotificationCenter.default.removeObserver(resign) }
            monitor = nil
            resign = nil
        }
    #endif
}

#if os(macOS)
    /// Reports the window this view is in, once it's in one.
    private struct WindowReader: NSViewRepresentable {
        let found: (NSWindow?) -> Void

        init(_ found: @escaping (NSWindow?) -> Void) {
            self.found = found
        }

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            DispatchQueue.main.async { [weak view] in found(view?.window) }
            return view
        }

        func updateNSView(_ view: NSView, context: Context) {}
    }
#else
    extension KeyChord {
        /// A key press in a SwiftUI view on iOS: the US key that types its character.
        @MainActor init?(_ press: KeyPress) {
            var modifiers: Set<Modifier> = []
            if press.modifiers.contains(.control) { modifiers.insert(.control) }
            if press.modifiers.contains(.option) { modifiers.insert(.option) }
            if press.modifiers.contains(.shift) { modifiers.insert(.shift) }
            if press.modifiers.contains(.command) { modifiers.insert(.command) }
            if let named = KeyEquivalents.named.first(where: { $0.1 == press.key }) {
                self.init(named.0, modifiers)
            } else if let key = Key(usCharacter: press.key.character) {
                self.init(key, modifiers)
            } else {
                return nil
            }
        }
    }
#endif
