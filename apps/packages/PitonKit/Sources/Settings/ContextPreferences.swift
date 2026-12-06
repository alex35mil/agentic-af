import Foundation

/// A box of the context panel (`[context] panels`).
public enum ContextBox: String, Sendable, CaseIterable, Identifiable {
    case work, changes, context, limits, environment

    public var id: String { rawValue }

    /// Whether the box has an extended form.
    public var extends: Bool {
        switch self {
        case .work, .changes, .context, .environment: true
        case .limits: false
        }
    }
}

/// The host's `[context]` values for this device (`config.client.toml`): which boxes the panel shows, in order, and
/// which are extended; this device's copy of them for starting offline. An unset value is the app's default.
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

    /// The extended boxes in effect: the host's for this device, else the last cached, else none.
    public func extended(_ state: DaemonState?) -> Set<ContextBox> {
        if let state { return Self.extended(in: state) ?? [] }
        let names = defaults.stringArray(forKey: Self.extendedCacheKey) ?? []
        return Set(names.compactMap(ContextBox.init(rawValue:)))
    }

    /// The extended list after `panel` switched mode: what the box's header button saves.
    public static func toggled(_ panel: ContextBox, in extended: Set<ContextBox>) -> JSON {
        var next = extended
        if next.contains(panel) { next.remove(panel) } else { next.insert(panel) }
        return .array(ContextBox.allCases.filter(next.contains).map { .string($0.rawValue) })
    }
}
