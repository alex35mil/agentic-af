import Foundation
import PitonBenchFixture
import PitonKit

/// How the fake daemon cuts what a session opens with and each `conversation.history` page: by entries, as the daemon
/// does (`cli/src/session/entries.rs`), or by raw items, as it did before #624 (`--paging items`, for before numbers).
enum Paging: String {
    case entries
    case items

    /// The daemon's default window when the app asks for none, and its item cap.
    static let limit = 50
    static let maxItems = 400

    /// Where a window of `limit` that ends before `end` starts, in items whose entries start at `starts` (`entryStarts`).
    func start(end: Int, limit: Int, starts: [Int]) -> Int {
        switch self {
        case .items:
            return max(end - limit, 0)
        case .entries:
            let before = starts.filter { $0 < end }
            guard !before.isEmpty else { return 0 }
            let first = before[max(before.count - limit, 0)]
            // At the cap, the entry in the way is cut to the room left (`entries::window_start`).
            return max(first, end - Self.maxItems)
        }
    }

    /// The index where each entry of `items` starts, oldest first, as the app groups them (PitonKit's public
    /// `SessionModel.entries`, pinned to the core's rule by its tests).
    static func entryStarts(_ items: [JSON]) -> [Int] {
        guard !items.isEmpty else { return [] }
        let line = LongConversation.snapshot(
            session: LongConversation.session, seq: 0, items: items, hasMore: false, title: "", status: .idle)
        guard let data = try? JSONEncoder().encode(line),
            let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data)
        else { preconditionFailure("the bench's items don't decode") }
        var model = SessionModel(session: LongConversation.session)
        try? model.apply(snapshot)
        let index = Dictionary(uniqueKeysWithValues: model.items.enumerated().map { ($1.id, $0) })
        return model.entries.compactMap { entry -> Int? in
            switch entry {
            case .tools(let run): (run.calls.map(\.id) + run.messages).compactMap { index[$0] }.min()
            case .user, .assistant, .summary, .notice, .run, .other: index[entry.id]
            }
        }
    }
}
