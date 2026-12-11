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

    /// A widget header's age: "now", else "4m ago".
    public static func ago(since date: Date, now: Date) -> String {
        switch short(since: date, now: now) {
        case "now": "now"
        case let age: "\(age) ago"
        }
    }

    /// What a header's age means, for its tooltip: "Updated 10:42", with the day when it isn't today.
    public static func updated(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let time =
            calendar.isDate(date, inSameDayAs: now)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        return "Updated \(time)"
    }
}
