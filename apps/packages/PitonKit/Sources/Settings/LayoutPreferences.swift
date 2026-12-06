import Foundation

/// How the session list draws a session (`[layout] session_cards`).
public enum SessionCards: String, Sendable, CaseIterable {
    /// Where it runs and its state, the title, then its item, draft, mode, clients, and last activity.
    case normal
    /// One line: its state's dot, the title, and the draft mark.
    case compact
}

/// The host's `[layout]` values for this device (`config.client.toml`), and this device's copy of them for starting
/// offline. The host checks every value; an unset one is the app's default.
public struct LayoutPreferences {
    let defaults: UserDefaults

    /// The client setting's key: the conversation column's maximum width, in points.
    public static let columnMaxWidthKey = "layout.column_max_width"
    /// The client setting's key: the session list's card density.
    public static let sessionCardsKey = "layout.session_cards"
    /// Where this device keeps the host's last values.
    static let cacheKey = "layout.shared.column_max_width"
    static let cardsCacheKey = "layout.shared.session_cards"
    /// The column's maximum width when the host sets none.
    public static let defaultColumnMaxWidth = 860
    /// The cards when the host sets none.
    public static let defaultSessionCards = SessionCards.normal
    /// The range the host accepts (`ColumnWidth::RANGE` in the daemon), for the Settings stepper.
    public static let columnMaxWidthRange = 480...2400

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The host's width for this device in a pushed state, or nil when it sets none.
    public static func columnMaxWidth(in state: DaemonState) -> Int? {
        switch state.setting(.client, columnMaxWidthKey)?.value {
        case .integer(let points)?: Int(points)
        case .number(let points)?: Int(points.rounded())
        case .null?, .bool?, .string?, .array?, .object?, nil: nil
        }
    }

    /// The host's cards for this device in a pushed state, or nil when it sets none.
    public static func sessionCards(in state: DaemonState) -> SessionCards? {
        switch state.setting(.client, sessionCardsKey)?.value {
        case .string(let name)?: SessionCards(rawValue: name)
        case .null?, .bool?, .integer?, .number?, .array?, .object?, nil: nil
        }
    }

    /// Keeps the host's values for this device, for the next offline start.
    public func cache(_ state: DaemonState) {
        switch Self.columnMaxWidth(in: state) {
        case let points?: defaults.set(points, forKey: Self.cacheKey)
        case nil: defaults.removeObject(forKey: Self.cacheKey)
        }
        switch Self.sessionCards(in: state) {
        case let cards?: defaults.set(cards.rawValue, forKey: Self.cardsCacheKey)
        case nil: defaults.removeObject(forKey: Self.cardsCacheKey)
        }
    }

    /// The width in effect: the host's for this device in `state`, else the last one cached, else the default.
    public func columnMaxWidth(_ state: DaemonState?) -> Int {
        if let state { return Self.columnMaxWidth(in: state) ?? Self.defaultColumnMaxWidth }
        return defaults.object(forKey: Self.cacheKey) as? Int ?? Self.defaultColumnMaxWidth
    }

    /// The cards in effect: the host's for this device in `state`, else the last ones cached, else the default.
    public func sessionCards(_ state: DaemonState?) -> SessionCards {
        if let state { return Self.sessionCards(in: state) ?? Self.defaultSessionCards }
        return defaults.string(forKey: Self.cardsCacheKey).flatMap(SessionCards.init(rawValue:))
            ?? Self.defaultSessionCards
    }
}
