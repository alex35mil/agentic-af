import Foundation

/// The host's `[layout]` values for this device (`config.client.toml`), and this device's copy of them for starting
/// offline. The host checks every value; an unset one is the app's default.
public struct LayoutPreferences {
    let defaults: UserDefaults

    /// The client setting's key: the conversation column's maximum width, in points.
    public static let columnMaxWidthKey = "layout.column_max_width"
    /// Where this device keeps the host's last value for it.
    static let cacheKey = "layout.shared.column_max_width"
    /// The column's maximum width when the host sets none.
    public static let defaultColumnMaxWidth = 860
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

    /// Keeps the host's width for this device, for the next offline start.
    public func cache(_ state: DaemonState) {
        switch Self.columnMaxWidth(in: state) {
        case let points?: defaults.set(points, forKey: Self.cacheKey)
        case nil: defaults.removeObject(forKey: Self.cacheKey)
        }
    }

    /// The width in effect: the host's for this device in `state`, else the last one cached, else the default.
    public func columnMaxWidth(_ state: DaemonState?) -> Int {
        if let state { return Self.columnMaxWidth(in: state) ?? Self.defaultColumnMaxWidth }
        return defaults.object(forKey: Self.cacheKey) as? Int ?? Self.defaultColumnMaxWidth
    }
}
