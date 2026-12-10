import Foundation
import Testing

@testable import PitonKit

/// The core's entries (`Fixtures/entries.json`, written by its tests from `cli/src/session/entries.rs`): items covering
/// every grouping case, and the entries the core makes of them, each as its items' ids. The conversation draws the
/// entries the core's windows count.
@Test func groupingFollowsTheCore() throws {
    struct Fixture: Decodable {
        let items: [Item]
        let entries: [[ItemID]]
    }
    let url = try #require(Bundle.module.url(forResource: "entries.json", withExtension: nil, subdirectory: "Fixtures"))
    let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    let entries = ConversationEntry.group(fixture.items.map(ItemDisplay.init), keeping: [])
    let spans: [[ItemID]] = entries.map { entry in
        switch entry {
        case .tools(let run): (run.messages + run.calls.map(\.id)).sorted()
        case .user, .assistant, .summary, .notice, .run, .other: [entry.id]
        }
    }
    #expect(spans == fixture.entries)
}
