import Foundation

/// When a connection checks that the daemon still answers. A connection can die without either end closing it: through
/// a local proxy (a VPN app's) whose leg to the Mac dropped, the app's leg stays open and silent, and nothing arrives
/// to say so. So a connection that hears nothing for a while, or waits too long for a reply, sends a probe (a ping),
/// and one that doesn't answer in time is closed. See "Lost replies" in docs/design.md.
public struct Liveness: Sendable, Equatable {
    /// Silence after which the connection probes.
    public var idle: Duration
    /// How long a request may wait for its reply, with nothing heard since it was sent, before the connection probes.
    public var overdue: Duration
    /// How long a probe may take. A live tailnet answers in milliseconds; the slowest seen took 2.6 s.
    public var answer: Duration
    /// How long a probe may go unanswered before returning to the foreground opens a replacement beside it: cheap, so
    /// early (a live tailnet answers in milliseconds).
    public var replaceAfter: Duration
    /// How long a probe may go unanswered before the connection reports itself unresponsive. Later than
    /// `replaceAfter`: the first ping after the phone wakes its radio often takes a few hundred milliseconds, and a
    /// slow answer isn't a drop to show.
    public var unresponsiveAfter: Duration
    /// The slowest transfer rate a working connection is expected to keep, in bytes per second. A message goes out
    /// whole, so a probe waits behind a large one still being written: each large transfer holds the probe back for as
    /// long as it takes at this rate.
    public var minimumRate: Int
    /// How long a request whose reply may be large (an image) holds the probe back.
    public var largeReply: Duration

    public init(
        idle: Duration = .seconds(5), overdue: Duration = .seconds(3), answer: Duration = .seconds(3),
        replaceAfter: Duration = .milliseconds(300), unresponsiveAfter: Duration = .seconds(1),
        minimumRate: Int = 64 * 1024, largeReply: Duration = .seconds(20)
    ) {
        self.idle = idle
        self.overdue = overdue
        self.answer = answer
        self.replaceAfter = replaceAfter
        self.unresponsiveAfter = unresponsiveAfter
        self.minimumRate = minimumRate
        self.largeReply = largeReply
    }

    /// What the connection does next.
    public enum Check: Sendable, Equatable {
        /// Nothing to check before `until`.
        case wait(until: ContinuousClock.Instant)
        /// Send a probe now.
        case probe
    }

    /// The next check, from when the daemon was last heard (`heard`: a line, or transfer progress), when the oldest
    /// request still waiting for its reply was sent (`waitingSince`), and until when a large transfer holds the probe
    /// back (`busyUntil`).
    public func next(
        now: ContinuousClock.Instant, heard: ContinuousClock.Instant, waitingSince: ContinuousClock.Instant?,
        busyUntil: ContinuousClock.Instant?
    ) -> Check {
        var due = heard + idle
        // A request sent after the last thing heard waits for a reply that should come within `overdue`.
        if let waitingSince, waitingSince >= heard {
            due = min(due, waitingSince + overdue)
        }
        if let busyUntil, busyUntil > due {
            due = busyUntil
        }
        return now >= due ? .probe : .wait(until: due)
    }

    /// How long writing `bytes` may hold the probe back.
    public func allowance(forWriting bytes: Int) -> Duration {
        .milliseconds(Int64(bytes) * 1000 / Int64(max(minimumRate, 1)))
    }
}

/// Bytes a transport has moved so far, each way: progress on a long transfer counts as life.
public struct Traffic: Sendable, Equatable {
    public var sent: Int64
    public var received: Int64

    public init(sent: Int64 = 0, received: Int64 = 0) {
        self.sent = sent
        self.received = received
    }
}
