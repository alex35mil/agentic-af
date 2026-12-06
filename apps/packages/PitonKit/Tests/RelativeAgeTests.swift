import Foundation
import Testing

@testable import PitonKit

@Test func agesAreOneRoundedDownUnit() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let ago = { (seconds: TimeInterval) in RelativeAge.short(since: now.addingTimeInterval(-seconds), now: now) }
    #expect(ago(0) == "now")
    #expect(ago(59) == "now")
    #expect(ago(60) == "1m")
    #expect(ago(3599) == "59m")
    #expect(ago(3600) == "1h")
    #expect(ago(86_399) == "23h")
    #expect(ago(86_400) == "1d")
    #expect(ago(6 * 86_400) == "6d")
    #expect(ago(7 * 86_400) == "1w")
    #expect(ago(-30) == "now", "a clock ahead of the host's never shows a negative age")
}

@Test func headerAgesSayAgoAndTheirTooltipTheTime() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let now = Date(timeIntervalSince1970: 1_000_000)
    #expect(RelativeAge.ago(since: now.addingTimeInterval(-10), now: now) == "now")
    #expect(RelativeAge.ago(since: now.addingTimeInterval(-120), now: now) == "2m ago")
    let today = RelativeAge.updated(now.addingTimeInterval(-120), now: now, calendar: calendar)
    #expect(today.hasPrefix("Updated "))
    #expect(today != RelativeAge.updated(now.addingTimeInterval(-3 * 86_400), now: now, calendar: calendar))
}
