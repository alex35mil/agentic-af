import Foundation

/// How long ago something happened, as the session list's cards say it: "now" under a minute, then minutes, hours,
/// days, and weeks, one unit, rounded down ("4m", "2h", "3d", "5w").
public enum RelativeAge {
    public static func short(since date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        let minutes = seconds / 60
        let hours = minutes / 60
        let days = hours / 24
        switch (minutes, hours, days) {
        case (0, _, _): return "now"
        case (_, 0, _): return "\(minutes)m"
        case (_, _, 0): return "\(hours)h"
        case (_, _, ..<7): return "\(days)d"
        default: return "\(days / 7)w"
        }
    }
}
