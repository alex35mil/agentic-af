import Foundation

extension Store {
    /// The store's connection to the daemon, as one state: set only by `next(_:)` from what happened. See "Lost replies"
    /// in docs/design.md.
    public enum Link: Sendable, Equatable {
        /// The device has no network: no attempt is made until it has one again. A Unix socket is never offline.
        case offline
        /// Opening a connection, subscribing, or resuming the watched sessions; `attempt` counts from 1 since the last
        /// connection that worked.
        case connecting(attempt: Int)
        /// The session list and every watched session have arrived, and the daemon answers.
        case connected
        /// A probe is out on a connection that went quiet, and hasn't been answered yet.
        case unresponsive
        /// Waiting before the next attempt, due `at`; `error` is why the last one ended.
        case retrying(error: String, attempt: Int, at: ContinuousClock.Instant)

        /// Whether requests can go now.
        public var isConnected: Bool {
            switch self {
            case .connected: true
            case .offline, .connecting, .unresponsive, .retrying: false
            }
        }

        /// What changes the link.
        enum Event: Sendable, Equatable {
            /// The device lost its network.
            case pathLost
            /// The device has a network again.
            case pathRestored
            /// An attempt starts.
            case connecting(attempt: Int)
            /// The session list and the watched sessions arrived.
            case ready
            /// A probe on a quiet connection is taking long.
            case unresponsive
            /// The daemon answered again.
            case responsive
            /// The connection ended, or an attempt failed: the next one is due `at`.
            case ended(error: String, attempt: Int, at: ContinuousClock.Instant)
        }

        /// The link after `event`.
        func next(_ event: Event) -> Link {
            switch event {
            case .pathLost:
                return .offline
            case .pathRestored:
                switch self {
                case .offline: return .connecting(attempt: 1)
                case .connecting, .connected, .unresponsive, .retrying: return self
                }
            case .connecting(let attempt):
                switch self {
                case .offline: return self
                case .connecting, .connected, .unresponsive, .retrying: return .connecting(attempt: attempt)
                }
            case .ready:
                return .connected
            case .unresponsive:
                switch self {
                case .connected: return .unresponsive
                case .offline, .connecting, .unresponsive, .retrying: return self
                }
            case .responsive:
                switch self {
                case .unresponsive: return .connected
                case .offline, .connecting, .connected, .retrying: return self
                }
            case .ended(let error, let attempt, let at):
                switch self {
                case .offline: return self
                case .connecting, .connected, .unresponsive, .retrying:
                    return .retrying(error: error, attempt: attempt, at: at)
                }
            }
        }
    }

    /// Why the store checks its connection now.
    public enum Wakeup: String, Sendable {
        /// The app came back to the foreground: iOS suspends it in the background, and its connection may have died
        /// meanwhile. An unanswered check opens a replacement beside it.
        case foreground
        /// The device's network changed (Wi-Fi to cellular, a VPN switching).
        case network
        /// The user asked to reconnect now (the connection's details): as coming back to the foreground, an unanswered
        /// check opens a replacement.
        case user
    }
}
