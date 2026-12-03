import Testing

@testable import PitonKit

/// Only the newest ticket is current; ending makes none current.
@MainActor @Test func onlyTheNewestTicketLands() {
    let generation = Generation()
    let first = generation.begin()
    #expect(generation.isCurrent(first))
    let second = generation.begin()
    #expect(!generation.isCurrent(first), "a reply to the older request is dropped")
    #expect(generation.isCurrent(second))
    generation.end()
    #expect(!generation.isCurrent(second), "left: nothing in flight lands")
}
