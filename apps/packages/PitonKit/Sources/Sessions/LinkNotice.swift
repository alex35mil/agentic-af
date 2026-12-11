import Foundation

/// What the apps show about the store's link over every screen: a line along the window's top edge and, under it, a
/// chip with the words. One state, changed only by `next(_:)`; the view draws it and sends it events (the link changed,
/// the user closed the chip or tapped the line, a deadline passed). See "Lost replies" in docs/design.md.
public enum LinkNotice: Sendable, Equatable {
    /// Nothing shown: connected, or connecting for less than `Timing.connectingGrace`.
    case hidden
    /// Connecting from nothing shown (a launch, a return to the foreground): shown only once it lasts until `showAt`,
    /// so a connection that opens at once doesn't flash.
    case pending(showAt: ContinuousClock.Instant)
    /// A problem, with the chip open or closed by the user. The line shows either way.
    case showing(Problem, chip: Chip)
    /// Back to connected after a problem was shown: "Connected" until `until`.
    case recovered(until: ContinuousClock.Instant)

    /// What's wrong, as shown.
    public enum Problem: Sendable, Equatable {
        /// Opening the first connection, or the first after the app came back.
        case connecting
        /// The daemon hasn't answered a probe on a quiet connection.
        case unresponsive
        /// The connection ended, and the next try waits.
        case waiting(Wait)
        /// The connection ended, and a try to open a new one is running.
        case retrying
        /// The device has no network.
        case offline

        /// Whether `other` is another problem, not the same outage at another step: a closed chip opens again for it.
        func differs(from other: Problem) -> Bool {
            switch (self, other) {
            case (.connecting, .connecting), (.unresponsive, .unresponsive), (.offline, .offline),
                (.waiting, .waiting), (.waiting, .retrying), (.retrying, .waiting), (.retrying, .retrying):
                false
            case (.connecting, _), (.unresponsive, _), (.waiting, _), (.retrying, _), (.offline, _): true
            }
        }
    }

    /// A wait before the next try, as shown.
    public enum Wait: Sendable, Equatable {
        /// Shorter than `Timing.countdownFrom`: no number, so the early quick retries don't flicker.
        case short
        /// Counted down to the next try, due `until`.
        case counted(until: ContinuousClock.Instant)

        /// The wait for a try due `at`, starting `now`.
        static func until(_ at: ContinuousClock.Instant, now: ContinuousClock.Instant) -> Wait {
            now.duration(to: at) >= Timing.countdownFrom ? .counted(until: at) : .short
        }
    }

    public enum Chip: Sendable, Equatable {
        case open
        /// The user closed it; the line stays, and a tap on it opens the chip again.
        case closed
    }

    public enum Timing {
        /// How long connecting from nothing shown waits before it shows.
        public static let connectingGrace: Duration = .seconds(1)
        /// How long "Connected" shows after a problem.
        public static let recovered: Duration = .seconds(2)
        /// The shortest wait for the next try that shows a countdown.
        public static let countdownFrom: Duration = .seconds(3)
    }

    public enum Event: Sendable, Equatable {
        /// The store's link is now `link`.
        case link(Store.Link, now: ContinuousClock.Instant)
        /// The user closed the chip.
        case closeChip
        /// The user tapped the line: the chip opens again.
        case tapLine
        /// `deadline` passed.
        case tick(now: ContinuousClock.Instant)
    }

    /// When the notice changes by itself: the view sends `tick` then.
    public var deadline: ContinuousClock.Instant? {
        switch self {
        case .hidden, .showing: nil
        case .pending(let showAt): showAt
        case .recovered(let until): until
        }
    }

    /// The notice after `event`.
    public func next(_ event: Event) -> LinkNotice {
        switch event {
        case .link(let link, let now):
            return linked(link, now: now)
        case .closeChip:
            switch self {
            case .showing(let problem, _): return .showing(problem, chip: .closed)
            case .hidden, .pending, .recovered: return self
            }
        case .tapLine:
            switch self {
            case .showing(let problem, _): return .showing(problem, chip: .open)
            case .hidden, .pending, .recovered: return self
            }
        case .tick(let now):
            switch self {
            case .pending(let showAt) where now >= showAt: return .showing(.connecting, chip: .open)
            case .recovered(let until) where now >= until: return .hidden
            case .hidden, .pending, .showing, .recovered: return self
            }
        }
    }

    private func linked(_ link: Store.Link, now: ContinuousClock.Instant) -> LinkNotice {
        switch link {
        case .connected:
            switch self {
            case .showing: return .recovered(until: now + Timing.recovered)
            case .hidden, .pending: return .hidden
            case .recovered: return self
            }
        case .connecting:
            switch self {
            // An attempt while a problem shows is still that outage, whatever its attempt number (`wake` resets it).
            case .showing(.connecting, _): return self
            case .showing: return showing(.retrying)
            case .pending: return self
            case .hidden, .recovered: return .pending(showAt: now + Timing.connectingGrace)
            }
        case .unresponsive:
            return showing(.unresponsive)
        case .retrying(_, _, let at):
            return showing(.waiting(.until(at, now: now)))
        case .offline:
            return showing(.offline)
        }
    }

    /// `problem` shown: the chip keeps the user's choice for the same problem, and opens for another one.
    private func showing(_ problem: Problem) -> LinkNotice {
        switch self {
        case .showing(let shown, let chip):
            return .showing(problem, chip: problem.differs(from: shown) ? .open : chip)
        case .hidden, .pending, .recovered:
            return .showing(problem, chip: .open)
        }
    }
}

extension LinkNotice.Problem {
    /// The chip's words for the link to `endpoint` at `now`. A Mac host's app reaches its own daemon over its socket:
    /// its words name the daemon, and it never loses a network.
    public func title(for endpoint: Endpoint, now: ContinuousClock.Instant = .now) -> String {
        switch (self, endpoint) {
        case (.connecting, .remote): "Connecting"
        case (.connecting, .local): "Starting"
        case (.unresponsive, .remote): "Not answering"
        case (.unresponsive, .local): "Daemon not answering"
        case (.waiting(.counted(let until)), .remote): "Reconnecting in \(Self.seconds(until, now: now)) s"
        case (.waiting(.counted(let until)), .local):
            "Daemon not running · retrying in \(Self.seconds(until, now: now)) s"
        case (.waiting(.short), .remote), (.retrying, .remote): "Reconnecting…"
        case (.waiting(.short), .local), (.retrying, .local): "Daemon not running"
        case (.offline, .remote), (.offline, .local): "No network"
        }
    }

    /// Whole seconds left until `until`, at least 1: the try is due within the last second.
    private static func seconds(_ until: ContinuousClock.Instant, now: ContinuousClock.Instant) -> Int {
        max(1, Int((now.duration(to: until) / .seconds(1)).rounded(.up)))
    }

    /// The details' sentence for the link to `endpoint`.
    public func explanation(for endpoint: Endpoint) -> String {
        switch (self, endpoint) {
        case (.connecting, .remote):
            "Opening a connection to Piton on \(endpoint.label)."
        case (.connecting, .local):
            "Connecting to this Mac's daemon."
        case (.unresponsive, .remote):
            "Piton on \(endpoint.label) isn't answering. If it doesn't soon, the app reconnects."
        case (.unresponsive, .local):
            "This Mac's daemon isn't answering. If it doesn't soon, the app reconnects."
        case (.waiting, .remote), (.retrying, .remote):
            "The connection to Piton on \(endpoint.label) dropped. The app keeps trying; what's waiting goes then."
        case (.waiting, .local), (.retrying, .local):
            "This Mac's daemon isn't running, or is restarting. Start it with piton daemon; what's waiting goes once it's back."
        case (.offline, .remote), (.offline, .local):
            "This device has no network. Nothing is tried until it's back; what's waiting is kept."
        }
    }
}
