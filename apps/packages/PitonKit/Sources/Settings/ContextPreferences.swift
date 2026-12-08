import Foundation

/// A box of the context panel (`[context] panels`).
public enum ContextBox: String, Sendable, CaseIterable, Identifiable {
    case work, diff, context, limits, environment

    public var id: String { rawValue }

    /// Whether the box has an extended form at all: Settings offers it whatever the session.
    public var extends: Bool {
        switch self {
        case .work, .diff, .context, .environment: true
        case .limits: false
        }
    }

    /// Whether this session's box shows more when extended: its mode switch shows only then. Context and Environment
    /// always draw another form; Work and Diff only when their facts hold something the default form leaves out.
    public func extends(in context: SessionContext) -> Bool {
        switch self {
        case .context, .environment: true
        case .limits: false
        case .work: context.work?.extendedAddsDetail ?? false
        case .diff: context.diff?.extendedAddsDetail ?? false
        }
    }
}

extension SessionContext.Work {
    /// The pull requests the default form lists. With several, the sublist keeps the open ones (open or draft, or not
    /// read yet), since a parent's finished children's PRs can be many; one is always shown.
    public var collapsedPullRequests: [SessionContext.PullRequest] {
        guard pullRequests.count > 1 else { return pullRequests }
        return pullRequests.filter { pull in
            switch pull.state {
            case .open?, .draft?, nil: true
            case .merged?, .closed?: false
            }
        }
    }

    /// Extended adds the plan row, each pull request's checks, and the finished pull requests the sublist leaves out.
    var extendedAddsDetail: Bool {
        plan != nil || pullRequests.contains { $0.checks != nil }
            || collapsedPullRequests.count < pullRequests.count
    }
}

extension SessionContext.Diff {
    /// Extended adds the biggest files and a footer: how many more files, how many are uncommitted, commits ahead and
    /// behind.
    var extendedAddsDetail: Bool {
        !listed.isEmpty || files > UInt64(listed.count) || uncommitted > 0 || ahead > 0 || behind > 0
    }
}

/// The host's `[context]` values for this device (`config.client.toml`): which boxes the panel shows, in order, and
/// which start extended; this device's copy of them for starting offline. An unset value is the app's default. A box
/// switched in one session is that session's alone (`ContextBoxModes`), never saved here.
public struct ContextPreferences {
    let defaults: UserDefaults

    public static let panelsKey = "context.panels"
    public static let extendedKey = "context.extended"
    static let panelsCacheKey = "context.shared.panels"
    static let extendedCacheKey = "context.shared.extended"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The host's boxes for this device in a pushed state, or nil when it sets none.
    public static func panels(in state: DaemonState) -> [ContextBox]? {
        list(state.setting(.client, panelsKey)?.value)
    }

    /// The host's extended boxes for this device in a pushed state, or nil when it sets none.
    public static func extended(in state: DaemonState) -> Set<ContextBox>? {
        list(state.setting(.client, extendedKey)?.value).map(Set.init)
    }

    /// A choice list as boxes, in order, each once; names this app doesn't know (a newer host) are skipped.
    static func list(_ value: JSON?) -> [ContextBox]? {
        switch value {
        case .array(let items)?:
            var seen = Set<ContextBox>()
            return items.compactMap { item -> ContextBox? in
                guard case .string(let name) = item, let panel = ContextBox(rawValue: name) else { return nil }
                return seen.insert(panel).inserted ? panel : nil
            }
        case .null?, .bool?, .integer?, .number?, .string?, .object?, nil: return nil
        }
    }

    /// Keeps the host's values for this device, for the next offline start.
    public func cache(_ state: DaemonState) {
        switch Self.panels(in: state) {
        case let panels?: defaults.set(panels.map(\.rawValue), forKey: Self.panelsCacheKey)
        case nil: defaults.removeObject(forKey: Self.panelsCacheKey)
        }
        switch Self.extended(in: state) {
        case let extended?: defaults.set(extended.map(\.rawValue).sorted(), forKey: Self.extendedCacheKey)
        case nil: defaults.removeObject(forKey: Self.extendedCacheKey)
        }
    }

    /// The boxes in effect: the host's for this device, else the last cached, else all of them.
    public func panels(_ state: DaemonState?) -> [ContextBox] {
        if let state { return Self.panels(in: state) ?? ContextBox.allCases }
        let cached = defaults.stringArray(forKey: Self.panelsCacheKey).map { names in
            Self.list(.array(names.map(JSON.string)))
        }
        return (cached ?? nil) ?? ContextBox.allCases
    }

    /// The boxes that start extended: the host's for this device, else the last cached, else none.
    public func extended(_ state: DaemonState?) -> Set<ContextBox> {
        if let state { return Self.extended(in: state) ?? [] }
        let names = defaults.stringArray(forKey: Self.extendedCacheKey) ?? []
        return Set(names.compactMap(ContextBox.init(rawValue:)))
    }

    /// The `[context] extended` list with `panel` switched: what Settings saves when a box's starting mode changes.
    public static func toggled(_ panel: ContextBox, in extended: Set<ContextBox>) -> JSON {
        var next = extended
        if next.contains(panel) { next.remove(panel) } else { next.insert(panel) }
        return .array(ContextBox.allCases.filter(next.contains).map { .string($0.rawValue) })
    }
}

/// The boxes switched in each session by their header button: that session's mode for them, for as long as the app
/// runs. A box not switched there follows `[context] extended`, so a changed setting still reaches it.
public struct ContextBoxModes: Equatable, Sendable {
    private var switched: [SessionKey: [ContextBox: Bool]] = [:]

    public init() {}

    /// Whether `box` is extended in `session`: its own mode when switched there, else the setting's.
    public func extended(_ box: ContextBox, in session: SessionKey, defaults: Set<ContextBox>) -> Bool {
        switched[session]?[box] ?? defaults.contains(box)
    }

    /// Switches `box` in `session` alone.
    public mutating func toggle(_ box: ContextBox, in session: SessionKey, defaults: Set<ContextBox>) {
        switched[session, default: [:]][box] = !extended(box, in: session, defaults: defaults)
    }
}
