import Testing

@testable import PitonKit

/// The store keeps the last few unwatched sessions' models: keeping one more drops the oldest, and watching one again
/// takes it out.
@Test func keptSessionsDropTheOldest() {
    var kept = KeptSessions(limit: 3)
    let first = [kept.keep(1), kept.keep(2), kept.keep(3)]
    #expect(first == [nil, nil, nil])
    let dropped = kept.keep(4)
    #expect(dropped == 1, "the oldest makes room")
    #expect(kept.sessions == [2, 3, 4])
    let taken = kept.take(3)
    let again = kept.take(3)
    #expect(taken)
    #expect(!again, "taken once")
    let none = kept.keep(2)
    #expect(none == nil, "kept again: the most recent, nothing dropped")
    #expect(kept.sessions == [4, 2])
}
