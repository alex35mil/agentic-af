import Foundation

/// Durations as the core words them (`runs::human` in `cli/src/session/runs.rs`, pinned by the `durations.json`
/// fixture): at most two units, the second left out when it's zero ("4s", "1m 3s", "8h 27m", "2d 3h"). The apps word a
/// running tool call's time with it as it ticks.
public enum Durations {
    public static func human(seconds: Int64) -> String {
        let secs = max(seconds, 0)
        let (minutes, hours, days) = (secs / 60, secs / 3600, secs / 86_400)
        let (big, bigUnit, small, smallUnit): (Int64, String, Int64, String)
        if days > 0 {
            (big, bigUnit, small, smallUnit) = (days, "d", hours % 24, "h")
        } else if hours > 0 {
            (big, bigUnit, small, smallUnit) = (hours, "h", minutes % 60, "m")
        } else if minutes > 0 {
            (big, bigUnit, small, smallUnit) = (minutes, "m", secs % 60, "s")
        } else {
            return "\(secs)s"
        }
        return small == 0 ? "\(big)\(bigUnit)" : "\(big)\(bigUnit) \(small)\(smallUnit)"
    }

    /// `milliseconds` in whole seconds, as `human` words them.
    public static func human(milliseconds: Int64) -> String {
        human(seconds: milliseconds / 1000)
    }
}
