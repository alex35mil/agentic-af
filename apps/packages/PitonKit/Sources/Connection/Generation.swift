import Foundation

/// Which of several overlapping requests for the same thing is current: each request takes a ticket when it starts,
/// and only the newest ticket's reply may land. An older reply that arrives late (after a newer request, or after the
/// thing it was for was left) is dropped, so it can't flash or replace what's on screen.
@MainActor
public final class Generation {
    /// One request's place in the order.
    public struct Ticket: Equatable, Sendable {
        fileprivate let value: UInt64
    }

    private var current: UInt64 = 0

    public init() {}

    /// A new request: every earlier ticket stops being current.
    public func begin() -> Ticket {
        current += 1
        return Ticket(value: current)
    }

    /// Whether `ticket`'s reply may land: no request began after it and nothing ended it.
    public func isCurrent(_ ticket: Ticket) -> Bool { ticket.value == current }

    /// Nothing in flight is current any more (what it was for was left).
    public func end() { current += 1 }
}
