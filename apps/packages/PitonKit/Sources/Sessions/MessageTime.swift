import Foundation

/// When a message was sent, as its header says it, in this device's calendar and time zone: the time today ("14:32"),
/// the weekday and time this past week ("Mon 14:32"), the date and time before ("Dec 1, 14:32"), with the year when it
/// isn't this year ("Dec 1, 2025, 14:32"). The time follows the device's 12- or 24-hour setting.
public enum MessageTime {
    /// `timestamp` is pi's: Unix milliseconds.
    public static func header(_ timestamp: Int64, now: Date, calendar: Calendar = .current, locale: Locale = .current)
        -> String
    {
        let date = Date(timeIntervalSince1970: TimeInterval(timestamp) / 1000)
        var time = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar)
        time.timeZone = calendar.timeZone
        let clock = date.formatted(time)
        if calendar.isDate(date, inSameDayAs: now) { return clock }
        let startOfToday = calendar.startOfDay(for: now)
        if let weekAgo = calendar.date(byAdding: .day, value: -6, to: startOfToday), date >= weekAgo, date < now {
            var weekday = Date.FormatStyle(locale: locale, calendar: calendar).weekday(.abbreviated)
            weekday.timeZone = calendar.timeZone
            return "\(date.formatted(weekday)) \(clock)"
        }
        var day = Date.FormatStyle(locale: locale, calendar: calendar).month(.abbreviated).day()
        if calendar.component(.year, from: date) != calendar.component(.year, from: now) {
            day = day.year()
        }
        day.timeZone = calendar.timeZone
        return "\(date.formatted(day)), \(clock)"
    }
}
