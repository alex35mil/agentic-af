import Foundation
import Testing

@testable import PitonKit

// What the apps show about the link over every screen (`LinkNotice`): when the line and chip show, what closing the
// chip does, and recovery.

private let start = ContinuousClock.now
private func at(_ seconds: Double) -> ContinuousClock.Instant { start + .milliseconds(Int64(seconds * 1000)) }
private func retrying(_ attempt: Int, due seconds: Double) -> Store.Link {
    .retrying(error: "connection lost", attempt: attempt, at: at(seconds))
}

@Test func connectingThatOpensAtOnceShowsNothing() {
    var notice = LinkNotice.hidden.next(.link(.connecting(attempt: 1), now: at(0)))
    #expect(notice == .pending(showAt: at(1)))
    #expect(notice.deadline == at(1))
    notice = notice.next(.link(.connected, now: at(0.08)))
    #expect(notice == .hidden, "connected inside the grace: nothing flashed")
}

@Test func connectingThatLastsShowsAfterItsGrace() {
    var notice = LinkNotice.hidden.next(.link(.connecting(attempt: 1), now: at(0)))
    #expect(notice.next(.tick(now: at(0.5))) == notice, "not yet")
    notice = notice.next(.tick(now: at(1)))
    #expect(notice == .showing(.connecting, chip: .open))
    notice = notice.next(.link(.connected, now: at(3)))
    #expect(notice == .recovered(until: at(5)))
    #expect(notice.next(.tick(now: at(5))) == .hidden)
}

@Test func otherProblemsShowAtOnce() {
    #expect(LinkNotice.hidden.next(.link(.unresponsive, now: at(0))) == .showing(.unresponsive, chip: .open))
    #expect(LinkNotice.hidden.next(.link(.offline, now: at(0))) == .showing(.offline, chip: .open))
    #expect(
        LinkNotice.hidden.next(.link(retrying(1, due: 2), now: at(0))) == .showing(.waiting(.short), chip: .open))
}

/// A wait under 3 s shows no number (the early quick retries); a longer one counts down to the next try, and a try
/// running is `retrying` (the line sweeps).
@Test func onlyALongWaitCountsDown() {
    let remote = Endpoint.remote(url: URL(string: "ws://mac.ts.net:7357")!)
    let short = LinkNotice.hidden.next(.link(retrying(2, due: 1.1), now: at(0)))
    #expect(short == .showing(.waiting(.short), chip: .open))
    #expect(LinkNotice.Problem.waiting(.short).title(for: remote, now: at(0)) == "Reconnecting…")
    let long = LinkNotice.hidden.next(.link(retrying(4, due: 8), now: at(0)))
    #expect(long == .showing(.waiting(.counted(until: at(8))), chip: .open))
    let counted = LinkNotice.Problem.waiting(.counted(until: at(8)))
    #expect(counted.title(for: remote, now: at(0)) == "Reconnecting in 8 s")
    #expect(counted.title(for: remote, now: at(5.5)) == "Reconnecting in 3 s")
    #expect(counted.title(for: remote, now: at(8)) == "Reconnecting in 1 s", "never 0: the try is due")
    #expect(long.next(.link(.connecting(attempt: 5), now: at(8))) == .showing(.retrying, chip: .open))
    #expect(LinkNotice.Problem.retrying.title(for: remote) == "Reconnecting…")
}

@Test func aClosedChipStaysClosedThroughTheSameOutage() {
    var notice = LinkNotice.hidden.next(.link(retrying(1, due: 1), now: at(0))).next(.closeChip)
    #expect(notice == .showing(.waiting(.short), chip: .closed))
    // Each attempt is `connecting` until it fails back to `retrying`: still the same outage, in the warning sweep.
    notice = notice.next(.link(.connecting(attempt: 2), now: at(1)))
    #expect(notice == .showing(.retrying, chip: .closed))
    notice = notice.next(.link(retrying(2, due: 5), now: at(1.5)))
    #expect(notice == .showing(.waiting(.counted(until: at(5))), chip: .closed))
    // `wake` resets the attempt to 1 mid-outage: still reconnecting, not connecting from nothing.
    notice = notice.next(.link(.connecting(attempt: 1), now: at(2)))
    #expect(notice == .showing(.retrying, chip: .closed))
}

@Test func anotherProblemOpensAClosedChip() {
    var notice = LinkNotice.hidden.next(.link(.unresponsive, now: at(0))).next(.closeChip)
    notice = notice.next(.link(retrying(1, due: 1.5), now: at(1)))
    #expect(notice == .showing(.waiting(.short), chip: .open))
    notice = notice.next(.closeChip).next(.link(.offline, now: at(2)))
    #expect(notice == .showing(.offline, chip: .open))
}

@Test func aTapOnTheLineOpensTheChip() {
    let closed = LinkNotice.hidden.next(.link(.offline, now: at(0))).next(.closeChip)
    #expect(closed.next(.tapLine) == .showing(.offline, chip: .open))
    #expect(LinkNotice.hidden.next(.tapLine) == .hidden)
    #expect(LinkNotice.hidden.next(.closeChip) == .hidden)
}

@Test func recoveryShowsConnectedThenNothing() {
    var notice = LinkNotice.hidden.next(.link(.unresponsive, now: at(0))).next(.closeChip)
    notice = notice.next(.link(.connected, now: at(1)))
    #expect(notice == .recovered(until: at(3)), "connected shows even after the chip was closed")
    #expect(notice.next(.tick(now: at(2))) == notice)
    // A new drop during recovery shows at once.
    #expect(notice.next(.link(.unresponsive, now: at(2))) == .showing(.unresponsive, chip: .open))
    // Connecting again during recovery waits its grace.
    #expect(notice.next(.link(.connecting(attempt: 1), now: at(2))) == .pending(showAt: at(3)))
    #expect(notice.next(.tick(now: at(3))) == .hidden)
}

@Test func aMacHostNamesItsDaemon() {
    let local = Endpoint.local(socket: "/tmp/piton.sock")
    let remote = Endpoint.remote(url: URL(string: "ws://mac.ts.net:7357")!)
    #expect(LinkNotice.Problem.retrying.title(for: local) == "Daemon not running")
    #expect(
        LinkNotice.Problem.waiting(.counted(until: at(8))).title(for: local, now: at(0))
            == "Daemon not running · retrying in 8 s")
    #expect(LinkNotice.Problem.unresponsive.title(for: local) == "Daemon not answering")
    #expect(LinkNotice.Problem.unresponsive.title(for: remote) == "Not answering")
    #expect(LinkNotice.Problem.unresponsive.explanation(for: remote).contains("mac.ts.net"))
    #expect(LinkNotice.Problem.retrying.explanation(for: local).contains("piton daemon"))
}
