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

/// What a sequence does in a block: run an action, or nothing (turning off what another layer binds).
public enum KeyAction: Sendable, Hashable {
    case action(AppAction)
    case off
}

/// One change of a `keyboard.edit`: set `sequence` to `binding`, or remove it from the block (nil).
public struct KeymapChange: Sendable, Hashable {
    public let sequence: KeySequence
    public let binding: KeyAction?

    public init(_ sequence: KeySequence, _ binding: KeyAction?) {
        self.sequence = sequence
        self.binding = binding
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
    /// In file order.
    public var bindings: [(KeySequence, KeyAction)]

    public init(
        context: [KeymapContext] = [], device: BlockDevice? = nil, overrides: Bool = false,
        bindings: [(KeySequence, KeyAction)]
    ) {
        self.context = context
        self.device = device
        self.overrides = overrides
        self.bindings = bindings
    }

    public static func == (a: KeymapBlock, b: KeymapBlock) -> Bool {
        a.context == b.context && a.device == b.device && a.overrides == b.overrides
            && a.bindings.map(\.0) == b.bindings.map(\.0) && a.bindings.map(\.1) == b.bindings.map(\.1)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(context)
        hasher.combine(device)
        hasher.combine(overrides)
        for (sequence, binding) in bindings {
            hasher.combine(sequence)
            hasher.combine(binding)
        }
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

    public enum BindingWire: Sendable, Hashable {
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
        bindings = try raw.sorted { $0.key < $1.key }.map { key, value in
            switch value {
            case .string(let name): (key, .action(name))
            case .bool(false): (key, .off)
            case .null, .bool, .integer, .number, .array, .object:
                throw DecodingError.dataCorruptedError(
                    forKey: .bindings, in: c, debugDescription: "\(key): expected an action's name or false")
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
    /// binding with an unreadable sequence or an unknown action is dropped alone.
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
        var bindings: [(KeySequence, KeyAction)] = []
        for (key, value) in self.bindings {
            guard let sequence = try? KeySequence(parsing: key) else {
                unknown.append(key)
                continue
            }
            switch value {
            case .off: bindings.append((sequence, .off))
            case .action(let name):
                guard let action = AppAction(rawValue: name) else {
                    unknown.append("\(key) = \(name)")
                    continue
                }
                bindings.append((sequence, .action(action)))
            }
        }
        return (KeymapBlock(context: context, device: device, overrides: overrides, bindings: bindings), unknown)
    }
}

/// One binding in effect, with where it comes from.
public struct ActiveBinding: Sendable, Hashable {
    public let sequence: KeySequence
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
    /// The action can't run in the context it's bound in. Not bound.
    case outsideContext
    /// Its first chord is taken by the system or a standard menu on this device. Not bound.
    case reserved
    /// Its first chord has no ⌘, ⌃, or ⌥ in a context that holds text. Not bound.
    case plainKey
    /// It's also the prefix of another binding active with it (or the other way round), and this one lost. Not bound.
    case prefixClash(KeySequence)
    /// It takes a sequence an earlier layer binds to `action`, and its block doesn't say `override = true`. Bound.
    case unmarkedOverride(AppAction)

    /// Whether the binding is still in effect.
    public var keepsBinding: Bool {
        switch self {
        case .outsideContext, .reserved, .plainKey, .prefixClash: false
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
        KeymapBlock(bindings: [
            (KeySequence(KeyChord(.n, [.command])), .action(.newSession)),
            (KeySequence(KeyChord(.n, [.shift, .command])), .action(.newEmptySession)),
            (KeySequence(KeyChord(.n, [.option, .command])), .action(.newSessionFromTracker)),
            (KeySequence(KeyChord(.n, [.option, .shift, .command])), .action(.newSessionFromRecent)),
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
            bindings: [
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
            bindings: [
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
        // Every selector's: ↩ (the search field's submit) runs a row's first action; these the rest. A row's action
        // with its own keymap action (an existing worker, in the new-session flow) runs on that action's binding.
        KeymapBlock(
            context: [.selector],
            bindings: [
                (KeySequence(KeyChord(.return, [.command])), .action(.selectorSecondary)),
                (KeySequence(KeyChord(.return, [.option])), .action(.selectorTertiary)),
                (KeySequence(KeyChord(.k, [.command])), .action(.selectorActions)),
                (KeySequence(KeyChord(.k, [.shift, .command])), .action(.selectorMenu)),
                (KeySequence(KeyChord(.return, [.option, .command])), .action(.newSessionExistingWorker)),
                // The new-session flow's: the projects over the step it's on.
                (KeySequence(KeyChord(.o, [.command])), .action(.changeProject)),
            ]),
        // The Inspector's: Esc goes back to the session, ⇥ toggles its view. ⌘W closes it and ⌘C copies what it shows
        // too, in the window's key handling before the keymap (they're the window and Edit menus', so no binding can
        // take them). A kind inside the Inspector that wants these keys binds them in its own context.
        KeymapBlock(
            context: [.inspector],
            bindings: [
                (KeySequence(KeyChord(.escape)), .action(.closeInspector)),
                (KeySequence(KeyChord(.tab)), .action(.toggleInspectorView)),
            ]),
    ]

    // MARK: Resolution

    /// Every binding active on `path`, one per sequence: the winner by context depth, then device specificity, then
    /// layer order. Bindings with an issue that removes them are left out; a winning `false` is kept (it's `.off`).
    public func active(on path: [KeymapContext]) -> [ActiveBinding] {
        resolved(on: path).compactMap { entry in
            entry.issues.allSatisfy(\.keepsBinding) ? entry.binding : nil
        }
    }

    /// What `sequence` does on `path`.
    public func resolve(_ sequence: KeySequence, on path: [KeymapContext]) -> Resolution {
        let active = active(on: path)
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

    /// Every sequence that runs `action` on `path`, in layer order.
    public func sequences(for action: AppAction, on path: [KeymapContext]) -> [ActiveBinding] {
        active(on: path).filter { $0.binding == .action(action) }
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

    /// The winning binding of each sequence on `path`, with its issues, in layer order.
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
            for (sequence, binding) in block.bindings {
                candidates.append(
                    Candidate(
                        binding: ActiveBinding(
                            sequence: sequence, binding: binding, context: block.innermost, block: block,
                            source: source),
                        depth: depth, specificity: block.device.specificity(on: device), order: order))
                order += 1
            }
        }
        let wins = { (a: Candidate, b: Candidate) -> Bool in
            (a.depth, a.specificity, a.order) > (b.depth, b.specificity, b.order)
        }
        // The winner per sequence, among the candidates that aren't refused outright.
        var winners: [KeySequence: Candidate] = [:]
        var refused: [(Candidate, [KeymapIssue])] = []
        for candidate in candidates {
            let issues = Self.ownIssues(candidate.binding, device: device)
            if !issues.isEmpty {
                refused.append((candidate, issues))
                continue
            }
            let sequence = candidate.binding.sequence
            if let current = winners[sequence], !wins(candidate, current) { continue }
            winners[sequence] = candidate
        }
        // Overrides: a user binding taking a sequence that an earlier layer binds to another action.
        func overrideIssue(_ winner: Candidate) -> KeymapIssue? {
            guard case .file = winner.binding.source, !winner.binding.block.overrides,
                case .action(let action) = winner.binding.binding
            else { return nil }
            let earlier = candidates.filter { other in
                other.binding.sequence == winner.binding.sequence && wins(winner, other)
                    && Self.ownIssues(other.binding, device: device).isEmpty
            }
            guard let taken = earlier.max(by: { wins($1, $0) }), case .action(let other) = taken.binding.binding,
                other != action
            else { return nil }
            return .unmarkedOverride(other)
        }
        // Prefix clashes: a sequence active with a longer one it starts. The deeper or later one keeps it.
        var lost: [KeySequence: KeySequence] = [:]
        let live = winners.values.filter { $0.binding.binding != .off }
        for a in live {
            for b in live where b.binding.sequence.extends(a.binding.sequence.chords) {
                let loser = wins(a, b) ? b : a
                let winner = loser.binding.sequence == a.binding.sequence ? b : a
                lost[loser.binding.sequence] = winner.binding.sequence
            }
        }
        var entries: [(Int, Entry)] = winners.values.map { winner in
            var issues: [KeymapIssue] = []
            if let other = lost[winner.binding.sequence] { issues.append(.prefixClash(other)) }
            if let issue = overrideIssue(winner) { issues.append(issue) }
            return (winner.order, Entry(binding: winner.binding, issues: issues))
        }
        entries += refused.map { ($0.0.order, Entry(binding: $0.0.binding, issues: $0.1)) }
        return entries.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// What's wrong with a binding on its own: outside its action's context, reserved, a plain key where text is
    /// typed. `false` has none.
    static func ownIssues(_ binding: ActiveBinding, device: ClientDevice) -> [KeymapIssue] {
        guard case .action(let action) = binding.binding else { return [] }
        var issues: [KeymapIssue] = []
        if !binding.context.isWithin(action.context) { issues.append(.outsideContext) }
        let first = binding.sequence.first
        if device.reservedChords.contains(first) { issues.append(.reserved) }
        if binding.context.takesTyping(first, for: action) { issues.append(.plainKey) }
        return issues
    }
}
