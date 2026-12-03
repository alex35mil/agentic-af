import Foundation

/// Key presses into actions: a state machine over the keymap's resolution. `idle` or `pending(prefix)`. A press that
/// completes a binding runs it; one that starts (or extends) longer bindings waits for the next; in `pending`, Esc or
/// anything else cancels and is dropped. No timeout. The platform feeds presses and does what `Outcome` says.
public struct SequenceMatcher: Sendable, Hashable {
    public enum State: Sendable, Hashable {
        case idle
        case pending([KeyChord])
    }

    /// What to do with the press.
    public enum Outcome: Sendable, Hashable {
        /// Run it; the key goes nowhere else.
        case run(AppAction)
        /// Wait for the next key; this one goes nowhere else.
        case pending([KeyChord])
        /// The pending sequence ended without an action; this key goes nowhere else.
        case cancelled
        /// A winning `false`: nothing runs, the key goes nowhere else.
        case off
        /// Not the keymap's: the key goes on (to the menus, the focused view).
        case passThrough
    }

    public private(set) var state: State = .idle

    public init() {}

    public mutating func press(_ chord: KeyChord, keymap: Keymap, path: [KeymapContext]) -> Outcome {
        switch state {
        case .idle:
            return advance([chord], keymap: keymap, path: path, cancelling: false)
        case .pending(let prefix):
            if chord == KeyChord(.escape) {
                state = .idle
                return .cancelled
            }
            return advance(prefix + [chord], keymap: keymap, path: path, cancelling: true)
        }
    }

    /// Focus moved, or something else ended the wait.
    public mutating func cancel() {
        state = .idle
    }

    private mutating func advance(
        _ chords: [KeyChord], keymap: Keymap, path: [KeymapContext], cancelling: Bool
    ) -> Outcome {
        switch keymap.resolve(KeySequence(chords), on: path) {
        case .action(let action):
            state = .idle
            return .run(action)
        case .prefix:
            state = .pending(chords)
            return .pending(chords)
        case .off:
            state = .idle
            return cancelling ? .cancelled : .off
        case .unbound:
            state = .idle
            return cancelling ? .cancelled : .passThrough
        }
    }
}

/// Whether a binding may be added, checked for every device the block it goes to covers.
public enum BindingCheck: Sendable, Hashable {
    case ok
    /// The action can't run in that context.
    case outsideContext
    /// The system or a standard menu takes its first chord on `device`.
    case reserved(ClientDevice)
    /// Its first chord has no ⌘, ⌃, or ⌥ in a context that holds text.
    case plainKey
    /// `action`, bound in `context`, already uses the sequence (or one that starts it, or that it starts) on `device`.
    case conflict(AppAction, KeymapContext, ClientDevice)
}

extension Keymap {
    /// Whether `sequence` may run `action` in `context`, written to a block for `device` (nil: every device).
    public func check(
        _ sequence: KeySequence, for action: AppAction, in context: KeymapContext, device target: BlockDevice?
    ) -> BindingCheck {
        if !context.isWithin(action.context) { return .outsideContext }
        let first = sequence.first
        if !first.hasCommandModifier && !first.key.isFunctionKey && context.acceptsText { return .plainKey }
        // Every path the new binding is active on: its context's and each one inside it.
        let paths = KeymapContext.allCases.filter { $0.isWithin(context) }.map(\.path)
        for device in target.devices where action.devices.contains(device) {
            if device.reservedChords.contains(first) { return .reserved(device) }
            let keymap = Keymap(file: file, device: device)
            for path in paths {
                for other in keymap.active(on: path) {
                    guard case .action(let otherAction) = other.binding, otherAction != action else { continue }
                    if other.sequence == sequence || other.sequence.extends(sequence.chords)
                        || sequence.extends(other.sequence.chords)
                    {
                        return .conflict(otherAction, other.context, device)
                    }
                }
            }
        }
        return .ok
    }
}

/// Where Settings' edits go: the block the daemon writes for a context and device (the last with exactly those and no
/// `override`), and how to take a shortcut away.
extension Keymap {
    /// The file index of the block written for `context` and `device`, if there's one.
    public func targetBlock(_ context: KeymapContext, _ device: BlockDevice?) -> Int? {
        let path = Array(context.path.dropFirst()).map(\.rawValue)
        return file.indices.last { index in
            let block = file[index]
            return block.context == path && block.device == device?.rawValue && !block.overrides
        }
    }

    /// The `keyboard.edit` that removes `binding` with "Applies to" set to `wanted`: the key is deleted when it's in
    /// the block Settings writes for its context and device; otherwise it's turned off with `false` in its own context,
    /// for devices at least as specific as its block's, so the `false` wins by precedence. `appendBlock` says the
    /// `false` must go in a new block at the end: the block Settings writes to comes before the binding's own (an
    /// `override` block later in the file), so a `false` there would lose on order.
    public func removal(of binding: ActiveBinding, applyingTo wanted: BlockDevice?) -> (
        context: KeymapContext, device: BlockDevice?, change: KeymapChange, appendBlock: Bool
    ) {
        let rank = { (device: BlockDevice?) -> Int in
            switch device {
            case nil: 0
            case .mobile?: 1
            case .mac?, .iphone?, .ipad?: 2
            }
        }
        let device = rank(wanted) >= rank(binding.block.device) ? wanted : binding.block.device
        let target = targetBlock(binding.context, device)
        switch binding.source {
        case .defaults:
            return (binding.context, device, KeymapChange(binding.sequence, .off), false)
        case .file(let index):
            let own = binding.block.device == device && target == index
            if own { return (binding.context, device, KeymapChange(binding.sequence, nil), false) }
            // The same context and device: a target before the source loses on order.
            let sameLevel = binding.block.device == device
            let before = target.map { $0 < index } ?? false
            return (binding.context, device, KeymapChange(binding.sequence, .off), sameLevel && before)
        }
    }
}

/// This device's copy of the host's keymap blocks, for starting offline: kept from every pushed daemon state.
public struct KeymapCache {
    let defaults: UserDefaults
    static let key = "keyboard.shortcuts"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func cache(_ state: DaemonState) {
        guard let data = try? JSONEncoder().encode(state.keyboardShortcuts) else { return }
        defaults.set(data, forKey: Self.key)
    }

    public func blocks() -> [KeymapBlockWire] {
        guard let data = defaults.data(forKey: Self.key) else { return [] }
        return (try? JSONDecoder().decode([KeymapBlockWire].self, from: data)) ?? []
    }
}

/// The command palette's matching: the query's characters appear in the title in order, ignoring case. Higher is
/// better: characters at word starts and runs of consecutive characters count more. nil: no match.
public enum FuzzyMatch {
    public static func score(_ query: String, in title: String) -> Int? {
        best(query, in: title)?.score
    }

    /// The characters of `title` the best-scoring match found, in order: what a view highlights. nil: no match; empty for
    /// an empty query.
    public static func matched(_ query: String, in title: String) -> [String.Index]? {
        guard let found = best(query, in: title) else { return nil }
        let indices = Array(title.indices)
        return found.offsets.map { indices[$0] }
    }

    /// The best of every place the query's first character starts, each continued greedily.
    private static func best(_ query: String, in title: String) -> (score: Int, offsets: [Int])? {
        let query = Array(query.lowercased().filter { !$0.isWhitespace })
        guard let first = query.first else { return (0, []) }
        // Lowercased one character at a time, so offsets stay the title's (a character can lowercase to several).
        let chars = title.map { Character($0.lowercased().first.map(String.init) ?? String($0)) }
        return chars.indices.filter { chars[$0] == first }
            .compactMap { match(query, in: chars, from: $0) }
            .max { $0.score < $1.score }
    }

    private static func match(_ query: [Character], in chars: [Character], from start: Int) -> (
        score: Int, offsets: [Int]
    )? {
        var score = 0
        var offsets: [Int] = []
        var index = start
        var previous: Int?
        for wanted in query {
            guard index < chars.count, let found = chars[index...].firstIndex(of: wanted) else { return nil }
            score += 1
            if found == 0 || !(chars[found - 1].isLetter || chars[found - 1].isNumber) { score += 3 }
            if let previous, found == previous + 1 { score += 2 }
            offsets.append(found)
            previous = found
            index = found + 1
        }
        return (score, offsets)
    }

    /// `items` matching `query`, best first; ties keep their order.
    public static func rank<T>(_ items: [T], query: String, title: (T) -> String) -> [T] {
        items.enumerated()
            .compactMap { offset, item in score(query, in: title(item)).map { (item, $0, offset) } }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.2 < $1.2 }
            .map(\.0)
    }
}
