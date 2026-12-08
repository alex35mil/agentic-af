import Foundation
import Testing

@testable import PitonKit

private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
    return calendar
}()

private let locale = Locale(identifier: "en_GB")

/// Unix milliseconds of a Berlin wall-clock time.
private func ms(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Int64 {
    let date = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    return Int64(date.timeIntervalSince1970 * 1000)
}

private func header(_ timestamp: Int64, now: Int64) -> String {
    MessageTime.header(
        timestamp, now: Date(timeIntervalSince1970: TimeInterval(now) / 1000), calendar: calendar, locale: locale)
}

/// Tuesday 8 December 2026, 15:00 in Berlin.
private let now = ms(2026, 12, 8, 15, 0)

@Test func todayShowsTheTime() {
    #expect(header(ms(2026, 12, 8, 14, 32), now: now) == "14:32")
    #expect(header(ms(2026, 12, 8, 0, 5), now: now) == "0:05")
}

@Test func thisWeekShowsTheWeekday() {
    #expect(header(ms(2026, 12, 7, 23, 59), now: now) == "Mon 23:59")
    #expect(header(ms(2026, 12, 2, 9, 0), now: now) == "Wed 9:00")
}

@Test func earlierShowsTheDateAndTheYearWhenItIsAnother() {
    #expect(header(ms(2026, 12, 1, 9, 0), now: now) == "1 Dec, 9:00")
    #expect(header(ms(2025, 12, 31, 18, 0), now: now) == "31 Dec 2025, 18:00")
}
