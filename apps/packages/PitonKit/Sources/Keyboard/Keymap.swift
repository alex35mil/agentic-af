import Foundation

// The keymap: blocks of bindings, each saying where they apply. The app's defaults are one value of the same type
// (`Keymap.defaults`); the user's blocks come from the host's `config.client.toml` (`[[keyboard.shortcuts]]`) and layer
// over them. One resolution (`resolve`) decides every key: the matcher, the Mac's key monitor, the iOS registrations,
// and the menus' shortcuts all use it.

/// The devices a block applies to, when it names them. A block without one applies everywhere.
public enum BlockDevice: String, CaseIterable, Sendable, Hashable, Codable {
    case mac
    /// iPhone and iPad.
    case mobile
    case iphone
    case ipad

    public var section: DeviceSection {
        switch self {
        case .mac: .mac
        case .mobile: .mobile
        case .iphone: .iphone
        case .ipad: .ipad
        }
    }

    public init?(section: DeviceSection) {
        switch section {
        case .default: return nil
        case .mac: self = .mac
        case .mobile: self = .mobile
        case .iphone: self = .iphone
        case .ipad: self = .ipad
        }
    }
}

/// A block's device: how specific it is (none < mobile < iphone/ipad, mac), and which devices it covers.
extension Optional where Wrapped == BlockDevice {
    public func covers(_ device: ClientDevice) -> Bool {
        switch self {
        case nil: true
        case .some(let block): device.sections.contains(block.section)
        }
    }

    /// Its rank among the sections that apply to `device` (0: every device); only meaningful when it covers it.
    public func specificity(on device: ClientDevice) -> Int {
        switch self {
        case nil: 0
        case .some(let block): device.sections.firstIndex(of: block.section) ?? 0
        }
    }

    /// The devices it covers.
    public var devices: [ClientDevice] { ClientDevice.allCases.filter { covers($0) } }
}

/// What a sequence does for the rows it applies to: run an action, or nothing (turning off what another layer binds).
public enum KeyAction: Sendable, Hashable {
    case action(AppAction)
    case off
}

/// Which rows a binding applies to: every row (and wherever rows don't come in kinds), or one kind's.
public enum RowScope: Sendable, Hashable {
    case every
    case kind(PickerRowKind)

    /// Whether it applies on a row of `kind` (nil: no row, or rows without kinds).
    public func covers(_ kind: PickerRowKind?) -> Bool {
        switch (self, kind) {
        case (.every, _): true
        case (.kind(let mine), .some(let kind)): mine == kind
        case (.kind, nil): false
        }
    }
}

/// A key's whole value in a block, as the file writes it: one action (or `false`) for every row, or one per kind.
public enum KeyValue: Sendable, Hashable {
    case every(KeyAction)
    case perKind([PickerRowKind: KeyAction])

    /// The bindings it makes: a plain name of a row action binds each kind the action has; anything else binds every
    /// row.
    public var scoped: [(RowScope, KeyAction)] {
        switch self {
        case .every(.off): return [(.every, .off)]
        case .every(.action(let action)):
            let kinds = action.rowKinds
            return kinds.isEmpty ? [(.every, .action(action))] : kinds.map { (.kind($0), .action(action)) }
        case .perKind(let kinds):
            return PickerRowKind.allCases.compactMap { kind in kinds[kind].map { (.kind(kind), $0) } }
        }
    }

    /// The value with `kind`'s entry set to `action` (nil: removed), written as simply as it reads: a plain name when
    /// that alone binds exactly these kinds, nil when nothing's left.
    public func setting(_ kind: PickerRowKind, to action: KeyAction?) -> KeyValue? {
        var kinds: [PickerRowKind: KeyAction] = [:]
        for (scope, value) in scoped {
            switch scope {
            case .kind(let k): kinds[k] = value
            case .every: for k in kind.context.rowKinds { kinds[k] = value }
            }
        }
        kinds[kind] = action
        return KeyValue.simplest(kinds)
    }

    /// One action for every row.
    public static func action(_ action: AppAction) -> KeyValue { .every(.action(action)) }

    /// A table of kinds as simply as it reads.
    public static func simplest(_ kinds: [PickerRowKind: KeyAction]) -> KeyValue? {
        guard !kinds.isEmpty else { return nil }
        let actions = Set(kinds.values)
        if actions.count == 1, let only = actions.first {
            switch only {
            case .action(let action) where Set(action.rowKinds) == Set(kinds.keys): return .every(only)
            case .off where Set(kinds.keys) == Set(kinds.keys.first.map { $0.context.rowKinds } ?? []):
                return .every(.off)
            case .action, .off: break
            }
        }
        return .perKind(kinds)
    }
}

/// One change of a `keyboard.edit`: set `sequence` to `value`, or remove it from the block (nil).
public struct KeymapChange: Sendable, Hashable {
    public let sequence: KeySequence
    public let value: KeyValue?

    public init(_ sequence: KeySequence, _ value: KeyValue?) {
        self.sequence = sequence
        self.value = value
    }
}

/// One binding of a block: a sequence, the rows it applies to, and what it does.
public struct KeymapBinding: Sendable, Hashable {
    public let sequence: KeySequence
    public let scope: RowScope
    public let action: KeyAction

    public init(_ sequence: KeySequence, _ action: KeyAction, scope: RowScope = .every) {
        self.sequence = sequence
        self.scope = scope
        self.action = action
    }
}

/// Where a block comes from: the app's defaults, or the host's file (its index there).
public enum BlockSource: Sendable, Hashable {
    case defaults
    case file(Int)
}

/// One block of bindings.
public struct KeymapBlock: Sendable, Hashable {
    /// The context path its bindings apply in, below `app`; empty: the window.
    public var context: [KeymapContext]
    public var device: BlockDevice?
    /// Its bindings take keys from other actions on purpose: no warning.
    public var overrides: Bool
    /// In file order; a key bound per kind is one binding per kind.
    public var bindings: [KeymapBinding]

    public init(
        context: [KeymapContext] = [], device: BlockDevice? = nil, overrides: Bool = false,
        bindings: [KeymapBinding]
    ) {
        self.context = context
        self.device = device
        self.overrides = overrides
        self.bindings = bindings
    }

    /// A block of plain values, each expanded as the file's would be (`KeyValue.scoped`).
    public init(
        context: [KeymapContext] = [], device: BlockDevice? = nil, overrides: Bool = false,
        values: [(KeySequence, KeyValue)]
    ) {
        self.init(
            context: context, device: device, overrides: overrides,
            bindings: values.flatMap { sequence, value in
                value.scoped.map { KeymapBinding(sequence, $0.1, scope: $0.0) }
            })
    }

    /// The context a binding applies in: the last name of its path, or `app`.
    public var innermost: KeymapContext { context.last ?? .app }

    /// The depth on `path` at which this block's context matches (0: the window), or nil when it doesn't: every name
    /// appears on the path, in order, not necessarily adjacent.
    public func depth(on path: [KeymapContext]) -> Int? {
        var index = 0
        var depth = 0
        for name in context {
            guard let found = path[index...].firstIndex(of: name) else { return nil }
            depth = found
            index = found + 1
        }
        return depth
    }
}

/// A block as the host sends it (`DaemonState.keyboardShortcuts`): names as written. A name this app doesn't know
/// (a newer host) makes the binding or block unknown, left out of the keymap and shown in Settings.
public struct KeymapBlockWire: Codable, Sendable, Hashable {
    public let context: [String]
    public let device: String?
    public let overrides: Bool
    /// Sorted by key: a block can't bind one sequence twice, so order inside it never decides anything.
    public let bindings: [(String, BindingWire)]

    /// A key's value as written: an action's name, `false`, or a table of row kinds (sorted by kind).
    public enum BindingWire: Sendable, Hashable {
        case action(String)
        case off
        case perKind([String: ActionWire])
    }

    public enum ActionWire: Sendable, Hashable {
        case action(String)
        case off
    }

    enum CodingKeys: String, CodingKey {
        case context, device, bindings
        case overrides = "override"
    }

    public init(context: [String], device: String?, overrides: Bool, bindings: [(String, BindingWire)]) {
        self.context = context
        self.device = device
        self.overrides = overrides
        self.bindings = bindings.sorted { $0.0 < $1.0 }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        context = try c.decodeIfPresent([String].self, forKey: .context) ?? []
        device = try c.decodeIfPresent(String.self, forKey: .device)
        overrides = try c.decodeIfPresent(Bool.self, forKey: .overrides) ?? false
        let raw = try c.decodeIfPresent([String: JSON].self, forKey: .bindings) ?? [:]
        let fail = { (key: String) in
            DecodingError.dataCorruptedError(
                forKey: .bindings, in: c, debugDescription: "\(key): expected an action's name, false, or row kinds")
        }
        bindings = try raw.sorted { $0.key < $1.key }.map { key, value in
            switch value {
            case .string(let name): return (key, .action(name))
            case .bool(false): return (key, .off)
            case .object(let kinds):
                var out: [String: ActionWire] = [:]
                for (kind, value) in kinds {
                    switch value {
                    case .string(let name): out[kind] = .action(name)
                    case .bool(false): out[kind] = .off
                    case .null, .bool, .integer, .number, .array, .object: throw fail(key)
                    }
                }
                return (key, .perKind(out))
            case .null, .bool, .integer, .number, .array: throw fail(key)
            }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if !context.isEmpty { try c.encode(context, forKey: .context) }
        try c.encodeIfPresent(device, forKey: .device)
        if overrides { try c.encode(true, forKey: .overrides) }
        var object: [String: JSON] = [:]
        for (key, value) in bindings {
            switch value {
            case .action(let name): object[key] = .string(name)
            case .off: object[key] = .bool(false)
            case .perKind(let kinds):
                object[key] = .object(
                    kinds.mapValues { value in
                        switch value {
                        case .action(let name): .string(name)
                        case .off: .bool(false)
                        }
                    })
            }
        }
        try c.encode(JSON.object(object), forKey: .bindings)
    }

    public static func == (a: KeymapBlockWire, b: KeymapBlockWire) -> Bool {
        a.context == b.context && a.device == b.device && a.overrides == b.overrides
            && a.bindings.map(\.0) == b.bindings.map(\.0) && a.bindings.map(\.1) == b.bindings.map(\.1)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(context)
        hasher.combine(device)
        hasher.combine(overrides)
        for (key, value) in bindings {
            hasher.combine(key)
            hasher.combine(value)
        }
    }

    /// The block, with what this app can't read: a block with an unknown context or device is dropped whole, a
    /// binding with an unreadable sequence, an unknown action, or an unknown kind is dropped alone (one kind of a
    /// table alone).
    public func parsed() -> (block: KeymapBlock?, unknown: [String]) {
        var unknown: [String] = []
        var context: [KeymapContext] = []
        for name in self.context {
            guard let parsed = KeymapContext(rawValue: name), parsed != .app else {
                return (nil, ["context \(name)"])
            }
            context.append(parsed)
        }
        var device: BlockDevice?
        if let name = self.device {
            guard let parsed = BlockDevice(rawValue: name) else { return (nil, ["device \(name)"]) }
            device = parsed
        }
        var values: [(KeySequence, KeyValue)] = []
        for (key, value) in self.bindings {
            guard let sequence = try? KeySequence(parsing: key) else {
                unknown.append(key)
                continue
            }
            func action(_ wire: ActionWire, _ label: String) -> KeyAction? {
                switch wire {
                case .off: return .off
                case .action(let name):
                    guard let action = AppAction(rawValue: name) else {
                        unknown.append("\(label) = \(name)")
                        return nil
                    }
                    return .action(action)
                }
            }
            switch value {
            case .off: values.append((sequence, .every(.off)))
            case .action(let name):
                if let parsed = action(.action(name), key) { values.append((sequence, .every(parsed))) }
            case .perKind(let kinds):
                var parsed: [PickerRowKind: KeyAction] = [:]
                for (name, wire) in kinds.sorted(by: { $0.key < $1.key }) {
                    guard let kind = PickerRowKind(rawValue: name), context.last?.rowKinds.contains(kind) == true
                    else {
                        unknown.append("\(key).\(name)")
                        continue
                    }
                    if let value = action(wire, "\(key).\(name)") { parsed[kind] = value }
                }
                if !parsed.isEmpty { values.append((sequence, .perKind(parsed))) }
            }
        }
        return (KeymapBlock(context: context, device: device, overrides: overrides, values: values), unknown)
    }
}

/// One binding in effect, with where it comes from.
public struct ActiveBinding: Sendable, Hashable {
    public let sequence: KeySequence
    /// The rows it applies to.
    public let scope: RowScope
    public let binding: KeyAction
    /// The context it applies in.
    public let context: KeymapContext
    public let block: KeymapBlock
    public let source: BlockSource
}

/// What a key sequence does now.
public enum Resolution: Sendable, Hashable {
    case action(AppAction)
    /// A winning `false`: nothing runs, and the key goes nowhere else.
    case off
    /// It starts longer active sequences.
    case prefix
    /// Nothing binds it.
    case unbound
}

/// Why a binding isn't bound, or is bound with a warning.
public enum KeymapIssue: Sendable, Hashable {
    /// The action can't run in the context it's bound in, or on the kind of row it's bound for. Not bound.
    case outsideContext
    /// Its first chord is taken by the system or a standard menu on this device. Not bound.
    case reserved
    /// Its first chord has no ⌘, ⌃, or ⌥ in a context that holds text, and the field uses it (`FieldUse`). Not bound.
    case fieldKey(FieldUse)
    /// It's also the prefix of another binding active with it (or the other way round), and this one lost. Not bound.
    case prefixClash(KeySequence)
    /// It takes a sequence an earlier layer binds to `action`, and its block doesn't say `override = true`. Bound.
    case unmarkedOverride(AppAction)

    /// Whether the binding is still in effect.
    public var keepsBinding: Bool {
        switch self {
        case .outsideContext, .reserved, .fieldKey, .prefixClash: false
        case .unmarkedOverride: true
        }
    }
}

/// The keymap of one device: the defaults and the host's blocks, resolved for a focus path on demand.
public struct Keymap: Sendable, Hashable {
    public let device: ClientDevice
    /// The host's blocks, as sent (every device's).
    public let file: [KeymapBlockWire]
    /// Defaults, then the file's readable blocks, for this device, with where each came from.
    public let layers: [(KeymapBlock, BlockSource)]
    /// What the file has that this app can't read.
    public let unknown: [String]

    public init(file: [KeymapBlockWire], device: ClientDevice, defaults: [KeymapBlock] = Keymap.defaults) {
        self.device = device
        self.file = file
        var layers: [(KeymapBlock, BlockSource)] = defaults.map { ($0, .defaults) }
        var unknown: [String] = []
        for (index, wire) in file.enumerated() {
            let (block, missing) = wire.parsed()
            unknown += missing
            if let block { layers.append((block, .file(index))) }
        }
        self.layers = layers.filter { $0.0.device.covers(device) }
        self.unknown = unknown
    }

    public static func == (a: Keymap, b: Keymap) -> Bool { a.device == b.device && a.file == b.file }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(device)
        hasher.combine(file)
    }

    /// The app's default bindings.
    public static let defaults: [KeymapBlock] = [
        KeymapBlock(values: [
            // ⌘ for an empty prompt, ⌃ for the tracker; ⇧ skips the projects for the project on screen. ⌃N is also
            // macOS's Emacs-style "move down a line" in text fields, which ↓ does too; ⌥N would take typing ˜ and ñ.
            (KeySequence(KeyChord(.n, [.command])), .action(.newSession)),
            (KeySequence(KeyChord(.n, [.control])), .action(.newSessionFromTracker)),
            (KeySequence(KeyChord(.n, [.shift, .command])), .action(.newSessionInCurrentProject)),
            (KeySequence(KeyChord(.n, [.control, .shift])), .action(.newSessionFromTrackerInCurrentProject)),
            (KeySequence(KeyChord(.r, [.control, .command])), .action(.renameSession)),
            (KeySequence(KeyChord(.delete, [.shift, .command])), .action(.stopSession)),
            (KeySequence(KeyChord(.p, [.command])), .action(.commandPalette)),
            (KeySequence(KeyChord(.t, [.command])), .action(.switchSession)),
            // In the window, not the session list: on the Mac the prompt box keeps focus, so the list rarely has it.
            (KeySequence(KeyChord(.down, [.option])), .action(.nextSession)),
            (KeySequence(KeyChord(.up, [.option])), .action(.previousSession)),
        ]),
        // The conversation's, so they work from its prompt box too. ⌥⌘ and the arrows: ⌘↑ and ⌘↓ are the box's own
        // (the text's start and end), ⌥↑ and ⌥↓ switch sessions, and ⌃ with an arrow is the Mac's.
        KeymapBlock(
            context: [.conversation],
            values: [
                (KeySequence(KeyChord(.up, [.option, .command])), .action(.scrollLinesUp)),
                (KeySequence(KeyChord(.down, [.option, .command])), .action(.scrollLinesDown)),
                (KeySequence(KeyChord(.up, [.option, .shift, .command])), .action(.scrollLineUp)),
                (KeySequence(KeyChord(.down, [.option, .shift, .command])), .action(.scrollLineDown)),
                (KeySequence(KeyChord(.left, [.option, .command])), .action(.scrollToFirstResponse)),
                (KeySequence(KeyChord(.right, [.option, .command])), .action(.scrollToLastResponse)),
                (KeySequence(KeyChord(.b, [.option, .command])), .action(.scrollToBottom)),
            ]),
        KeymapBlock(
            context: [.prompt],
            values: [
                (KeySequence(KeyChord(.m, [.shift, .command])), .action(.changeModel)),
                (KeySequence(KeyChord(.t, [.shift, .command])), .action(.changeThinking)),
                (KeySequence(KeyChord(.a, [.shift, .command])), .action(.attachImages)),
                (KeySequence(KeyChord(.i, [.shift, .command])), .action(.focusImages)),
                // ↩ sends (steering while the agent works), ⌥↩ follows up; ⇧↩ breaks the line.
                (KeySequence(KeyChord(.return)), .action(.steer)),
                (KeySequence(KeyChord(.return, [.option])), .action(.followUp)),
                // In an empty box only; with text, ↑ moves the caret.
                (KeySequence(KeyChord(.up)), .action(.editQueued)),
                // Only while a queued message is open in the box: Cancel's key.
                (KeySequence(KeyChord(.escape)), .action(.cancelEdit)),
            ]),
        // Every picker's: a row's actions (⌘K), the page's menu (⇧⌘K), the new-session flow's projects over the step
        // it's on (⌘O), and the session picker's row (↩; each picker context inside binds its own ↩).
        KeymapBlock(
            context: [.picker],
            values: [
                (KeySequence(KeyChord(.k, [.command])), .every(.action(.pickerShowActions))),
                (KeySequence(KeyChord(.k, [.shift, .command])), .every(.action(.pickerShowMenu))),
                (KeySequence(KeyChord(.o, [.command])), .every(.action(.changeProject))),
                (KeySequence(KeyChord(.return)), .every(.action(.sessionShow))),
            ]),
        // A row action's place sets its default key: first ↩, then ⌘↩, ⌥↩, ⌃↩. Folders and tabs move on → and ←,
        // giving the keys back to the field's caret while a query is typed.
        KeymapBlock(
            context: [.picker, .projects],
            values: [
                (
                    KeySequence(KeyChord(.return)),
                    .perKind([.project: .action(.projectChoose), .folder: .action(.folderToggle)])
                ),
                (KeySequence(KeyChord(.return, [.command])), .every(.action(.projectPromptInNewWorker))),
                (KeySequence(KeyChord(.return, [.option])), .every(.action(.projectPromptInSource))),
                (KeySequence(KeyChord(.return, [.control])), .every(.action(.projectPickTrackerIssue))),
                (KeySequence(KeyChord(.return, [.option, .command])), .every(.action(.projectPromptInExistingWorker))),
                (KeySequence(KeyChord(.right)), .every(.action(.folderOpen))),
                (
                    KeySequence(KeyChord(.left)),
                    .perKind([.folder: .action(.folderClose), .project: .action(.projectSelectParentFolder)])
                ),
            ]),
        KeymapBlock(
            context: [.picker, .tracker],
            values: [
                (
                    KeySequence(KeyChord(.return)),
                    .perKind([.new: .action(.itemStartSession), .started: .action(.itemSwitchToSession)])
                ),
                (
                    KeySequence(KeyChord(.return, [.command])),
                    .perKind([.new: .action(.itemEditPrompt), .started: .action(.itemPromptInItsWorker)])
                ),
                (KeySequence(KeyChord(.right)), .every(.action(.trackerNextTab))),
                (KeySequence(KeyChord(.left)), .every(.action(.trackerPreviousTab))),
            ]),
        KeymapBlock(
            context: [.picker, .workers], values: [(KeySequence(KeyChord(.return)), .every(.action(.workerPromptHere)))]
        ),
        KeymapBlock(
            context: [.picker, .commandPalette],
            values: [(KeySequence(KeyChord(.return)), .every(.action(.paletteRunCommand)))]),
        // The Inspector's: Esc goes back to the session, ⇥ toggles its view. ⌘W closes it and ⌘C copies what it shows
        // too, in the window's key handling before the keymap (they're the window and Edit menus', so no binding can
        // take them). A kind inside the Inspector that wants these keys binds them in its own context.
        KeymapBlock(
            context: [.inspector],
            values: [
                (KeySequence(KeyChord(.escape)), .action(.closeInspector)),
                (KeySequence(KeyChord(.tab)), .action(.toggleInspectorView)),
            ]),
    ]

    // MARK: Resolution

    /// Every binding active on `path` with a row of `kind` selected (nil: none, or rows without kinds), one per
    /// sequence: the winner by context depth, then device specificity, then layer order. Bindings with an issue that
    /// removes them are left out; a winning `false` is kept (it's `.off`).
    public func active(on path: [KeymapContext], kind: PickerRowKind? = nil) -> [ActiveBinding] {
        resolved(on: path).compactMap { entry in
            entry.issues.allSatisfy(\.keepsBinding) && entry.binding.scope.covers(kind) ? entry.binding : nil
        }
        .winnersBySequence()
    }

    /// What `sequence` does on `path` with a row of `kind` selected.
    public func resolve(_ sequence: KeySequence, on path: [KeymapContext], kind: PickerRowKind? = nil) -> Resolution {
        let active = active(on: path, kind: kind)
        if let exact = active.first(where: { $0.sequence == sequence }) {
            switch exact.binding {
            case .action(let action): return .action(action)
            case .off:
                return active.contains { $0.sequence.extends(sequence.chords) && $0.binding != .off }
                    ? .prefix : .off
            }
        }
        return active.contains { $0.sequence.extends(sequence.chords) && $0.binding != .off } ? .prefix : .unbound
    }

    /// Every sequence that runs `action` on `path` with a row of `kind` selected, in layer order. For a row action
    /// without a kind given, its first kind's.
    public func sequences(for action: AppAction, on path: [KeymapContext], kind: PickerRowKind? = nil)
        -> [ActiveBinding]
    {
        active(on: path, kind: kind ?? action.rowKinds.first).filter { $0.binding == .action(action) }
    }

    /// The first single-chord sequence that runs `action` on `path`: what a menu item shows.
    public func menuChord(for action: AppAction, on path: [KeymapContext]) -> KeyChord? {
        sequences(for: action, on: path).first { $0.sequence.chords.count == 1 }?.sequence.first
    }

    /// One resolved binding and its issues.
    public struct Entry: Sendable, Hashable {
        public let binding: ActiveBinding
        public let issues: [KeymapIssue]
    }

    /// The winning binding of each sequence and row scope on `path`, with its issues, in layer order. A binding for
    /// one kind and one for every row are both kept: `active` picks per kind, the kind's own winning when it's deeper
    /// or later.
    public func resolved(on path: [KeymapContext]) -> [Entry] {
        // Candidates: every binding whose block matches the path.
        struct Candidate {
            let binding: ActiveBinding
            let depth: Int
            let specificity: Int
            let order: Int
        }
        var candidates: [Candidate] = []
        var order = 0
        for (block, source) in layers {
            guard let depth = block.depth(on: path) else { continue }
            for entry in block.bindings {
                let (sequence, scope, binding) = (entry.sequence, entry.scope, entry.action)
                candidates.append(
                    Candidate(
                        binding: ActiveBinding(
                            sequence: sequence, scope: scope, binding: binding, context: block.innermost,
                            block: block, source: source),
                        depth: depth, specificity: block.device.specificity(on: device), order: order))
                order += 1
            }
        }
        // Two scopes meet when one row gets both: the same kind, or every row and any kind.
        func meet(_ a: RowScope, _ b: RowScope) -> Bool {
            switch (a, b) {
            case (.every, _), (_, .every): true
            case (.kind(let x), .kind(let y)): x == y
            }
        }
        struct Slot: Hashable {
            let sequence: KeySequence
            let scope: RowScope
        }
        let wins = { (a: Candidate, b: Candidate) -> Bool in
            (a.depth, a.specificity, a.order) > (b.depth, b.specificity, b.order)
        }
        // The winner per sequence and scope, among the candidates that aren't refused outright; a scope another one
        // beats on every row it covers drops out.
        var winners: [Slot: Candidate] = [:]
        var refused: [(Candidate, [KeymapIssue])] = []
        for candidate in candidates {
            let issues = Self.ownIssues(candidate.binding, device: device)
            if !issues.isEmpty {
                refused.append((candidate, issues))
                continue
            }
            let slot = Slot(sequence: candidate.binding.sequence, scope: candidate.binding.scope)
            if let current = winners[slot], !wins(candidate, current) { continue }
            winners[slot] = candidate
        }
        for (slot, candidate) in winners where slot.scope != .every {
            // A kind's binding a later or deeper one for every row beats.
            if let every = winners[Slot(sequence: slot.sequence, scope: .every)], wins(every, candidate) {
                winners[slot] = nil
            }
        }
        // Overrides: a user binding taking a sequence that an earlier layer binds, for the same rows, to another action.
        func overrideIssue(_ winner: Candidate) -> KeymapIssue? {
            guard case .file = winner.binding.source, !winner.binding.block.overrides,
                case .action(let action) = winner.binding.binding
            else { return nil }
            let earlier = candidates.filter { other in
                other.binding.sequence == winner.binding.sequence && meet(other.binding.scope, winner.binding.scope)
                    && wins(winner, other) && Self.ownIssues(other.binding, device: device).isEmpty
            }
            guard let taken = earlier.max(by: { wins($1, $0) }), case .action(let other) = taken.binding.binding,
                other != action
            else { return nil }
            return .unmarkedOverride(other)
        }
        // Prefix clashes: a sequence active with a longer one it starts, for rows they share. The deeper or later one
        // keeps it.
        var lost: [Slot: KeySequence] = [:]
        let live = winners.values.filter { $0.binding.binding != .off }
        for a in live {
            for b in live
            where b.binding.sequence.extends(a.binding.sequence.chords) && meet(a.binding.scope, b.binding.scope) {
                let loser = wins(a, b) ? b : a
                let winner = loser.binding.sequence == a.binding.sequence ? b : a
                lost[Slot(sequence: loser.binding.sequence, scope: loser.binding.scope)] = winner.binding.sequence
            }
        }
        var entries: [(Int, Entry)] = winners.values.map { winner in
            var issues: [KeymapIssue] = []
            if let other = lost[Slot(sequence: winner.binding.sequence, scope: winner.binding.scope)] {
                issues.append(.prefixClash(other))
            }
            if let issue = overrideIssue(winner) { issues.append(issue) }
            return (winner.order, Entry(binding: winner.binding, issues: issues))
        }
        entries += refused.map { ($0.0.order, Entry(binding: $0.0.binding, issues: $0.1)) }
        return entries.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// What's wrong with a binding on its own: outside its action's context or kinds, reserved, a key the focused field
    /// uses. `false` has none.
    static func ownIssues(_ binding: ActiveBinding, device: ClientDevice) -> [KeymapIssue] {
        guard case .action(let action) = binding.binding else { return [] }
        var issues: [KeymapIssue] = []
        let fitsKind: Bool =
            switch binding.scope {
            case .every: action.rowKinds.isEmpty
            case .kind(let kind): action.rowKinds.contains(kind)
            }
        if !binding.context.isWithin(action.context) || !fitsKind { issues.append(.outsideContext) }
        let first = binding.sequence.first
        if device.reservedChords.contains(first) { issues.append(.reserved) }
        if let use = binding.context.refusal(first, for: action) { issues.append(.fieldKey(use)) }
        return issues
    }
}

extension [ActiveBinding] {
    /// One per sequence: a kind's own binding over one for every row (both already passed `covers`), else the first.
    fileprivate func winnersBySequence() -> [ActiveBinding] {
        var seen: [KeySequence: Int] = [:]
        var out: [ActiveBinding] = []
        for binding in self {
            if let index = seen[binding.sequence] {
                if case .kind = binding.scope, case .every = out[index].scope { out[index] = binding }
                continue
            }
            seen[binding.sequence] = out.count
            out.append(binding)
        }
        return out
    }
}
