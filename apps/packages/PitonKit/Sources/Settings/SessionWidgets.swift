import Foundation

/// A widget of the session's view: an entry's `name` in `[session] widgets`.
public enum SessionWidget: String, Sendable, CaseIterable, Identifiable {
    case work, diff, context, limits, environment

    public var id: String { rawValue }

    /// Whether the widget has an extended form at all: Settings offers it whatever the session.
    public var extends: Bool {
        switch self {
        case .work, .diff, .context, .environment: true
        case .limits: false
        }
    }

    /// Whether this session's widget shows more when extended: its mode switch shows only then. Context and Environment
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
    /// Extended adds the current item's plan row, its pull requests' checks, and the finished children the default
    /// form leaves out, and lists every History item (History exists only with more than one, and its default form is
    /// one row).
    var extendedAddsDetail: Bool {
        current?.extendedAddsDetail ?? false || history != nil
    }
}

extension SessionContext.CurrentItem {
    /// The children the default form lists: the open ones, since a parent's finished children can be many.
    public var collapsedChildren: [SessionContext.WorkChild] {
        children.filter { child in
            switch child.progress {
            case .open: true
            case .done, .canceled: false
            }
        }
    }

    var extendedAddsDetail: Bool {
        plan != nil || pullRequests.contains { $0.checks != nil } || collapsedChildren.count < children.count
    }
}

extension SessionContext.Diff {
    /// Extended adds the biggest files and a footer: how many more files, how many are uncommitted, commits ahead and
    /// behind.
    var extendedAddsDetail: Bool {
        !listed.isEmpty || files > UInt64(listed.count) || uncommitted > 0 || ahead > 0 || behind > 0
    }
}

/// A device's widgets (`[session] widgets` in `config.client.toml`): which the session's view shows, in order, and
/// which start extended. Each entry is a widget's name, or a table with its `name` and options.
public struct SessionWidgetList: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let widget: SessionWidget
        public let extended: Bool
    }

    public let entries: [Entry]

    /// Unset: every widget, in order, none extended.
    public static let all = SessionWidgetList(
        entries: SessionWidget.allCases.map { Entry(widget: $0, extended: false) })

    init(entries: [Entry]) {
        self.entries = entries
    }

    /// The setting's value: names and tables, in order, each widget once; names this app doesn't know (a newer host)
    /// are skipped. nil when it isn't a list (unset).
    public init?(_ value: JSON?) {
        guard case .array(let items)? = value else { return nil }
        var seen = Set<SessionWidget>()
        entries = items.compactMap { item -> Entry? in
            let entry: Entry?
            switch item {
            case .string(let name): entry = SessionWidget(rawValue: name).map { Entry(widget: $0, extended: false) }
            case .object(let table):
                entry = table["name"]?.string.flatMap(SessionWidget.init(rawValue:)).map { widget in
                    Entry(widget: widget, extended: table["extended"] == .bool(true))
                }
            case .null, .bool, .integer, .number, .array: entry = nil
            }
            guard let entry, seen.insert(entry.widget).inserted else { return nil }
            return entry
        }
    }

    /// The value Settings writes: a widget with no option set by its name, else a table with its name and options.
    public var json: JSON {
        .array(
            entries.map { entry in
                entry.extended
                    ? .object(["name": .string(entry.widget.rawValue), "extended": .bool(true)])
                    : .string(entry.widget.rawValue)
            })
    }

    public var widgets: [SessionWidget] { entries.map(\.widget) }

    /// The widgets that start extended.
    public var extended: Set<SessionWidget> { Set(entries.filter(\.extended).map(\.widget)) }

    /// The list with `widget` shown (added last, in its default form) or hidden.
    public func showing(_ widget: SessionWidget, _ shown: Bool) -> Self {
        let rest = entries.filter { $0.widget != widget }
        return Self(entries: shown ? rest + [Entry(widget: widget, extended: false)] : rest)
    }

    /// The list with `widget` moved `offset` places; unchanged when it isn't listed or would leave the list.
    public func moving(_ widget: SessionWidget, by offset: Int) -> Self {
        var next = entries
        guard let index = next.firstIndex(where: { $0.widget == widget }), next.indices.contains(index + offset)
        else { return self }
        next.swapAt(index, index + offset)
        return Self(entries: next)
    }

    /// The list with `widget` starting extended or not; a widget with one form, or one not listed, stays as it is.
    public func extending(_ widget: SessionWidget, _ extended: Bool) -> Self {
        guard widget.extends else { return self }
        return Self(
            entries: entries.map { $0.widget == widget ? Entry(widget: widget, extended: extended) : $0 })
    }
}

/// The host's `[session] widgets` for this device, and this device's copy of it for starting offline. Unset is every
/// widget (`SessionWidgetList.all`). A widget switched in one session is that session's alone (`SessionWidgetModes`),
/// never saved here.
public struct SessionWidgetPreferences {
    let defaults: UserDefaults

    public static let key = "session.widgets"
    static let cacheKey = "session.shared.widgets"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The host's list for this device in a pushed state, or nil when it sets none.
    public static func widgets(in state: DaemonState) -> SessionWidgetList? {
        SessionWidgetList(state.setting(.client, key)?.value)
    }

    /// Keeps the host's list for this device, for the next offline start.
    public func cache(_ state: DaemonState) {
        switch Self.widgets(in: state).flatMap({ try? JSONEncoder().encode($0.json) }) {
        case let data?: defaults.set(data, forKey: Self.cacheKey)
        case nil: defaults.removeObject(forKey: Self.cacheKey)
        }
    }

    /// The list in effect: the host's for this device, else the last cached, else every widget.
    public func widgets(_ state: DaemonState?) -> SessionWidgetList {
        if let state { return Self.widgets(in: state) ?? .all }
        let cached = defaults.data(forKey: Self.cacheKey).flatMap { try? JSONDecoder().decode(JSON.self, from: $0) }
        return SessionWidgetList(cached) ?? .all
    }
}

/// The widgets switched in each session by their header button: that session's mode for them, for as long as the app
/// runs. A widget not switched there follows its setting, so a changed setting still reaches it.
public struct SessionWidgetModes: Equatable, Sendable {
    private var switched: [SessionKey: [SessionWidget: Bool]] = [:]

    public init() {}

    /// Whether `widget` is extended in `session`: its own mode when switched there, else the setting's.
    public func extended(_ widget: SessionWidget, in session: SessionKey, defaults: Set<SessionWidget>) -> Bool {
        switched[session]?[widget] ?? defaults.contains(widget)
    }

    /// Switches `widget` in `session` alone.
    public mutating func toggle(_ widget: SessionWidget, in session: SessionKey, defaults: Set<SessionWidget>) {
        switched[session, default: [:]][widget] = !extended(widget, in: session, defaults: defaults)
    }
}
