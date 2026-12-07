import Foundation

/// One session's view as a client sees it: apply the daemon's snapshot, then its changes in order. A model kept from
/// earlier (a dropped connection, a session watched again) is brought current by a catch-up.
public struct SessionModel: Sendable, Hashable {
    public let session: SessionKey
    /// The items, oldest first, each with what the conversation shows of it: worked out here when the item changes, so a view
    /// redrawing does none of it.
    public private(set) var displays: [ItemDisplay] = []
    public var items: [Item] { displays.map(\.item) }
    public private(set) var state: ViewState?
    /// The last applied `seq`.
    public private(set) var seq: UInt64 = 0
    public private(set) var hasMore = false
    /// The view the items are of, from its snapshot; nil before the first snapshot and after a `reset` until the next
    /// one, when the items are stale.
    private var view: ViewID?

    public init(session: SessionKey) {
        self.session = session
    }

    /// Where to catch this copy up from (`session.watch`'s `from`); nil while it waits for a snapshot.
    public var resumePoint: ResumePoint? {
        view.map { ResumePoint(view: $0, seq: seq) }
    }

    public enum ApplyError: Error, Equatable {
        /// A change arrived out of order; re-watch from `seq` (or without `from`).
        case gap(expected: UInt64, got: UInt64)
        /// A change references an item the model doesn't have.
        case unknownItem(ItemID)
        case wrongSession(SessionKey)
        /// A catch-up for another view than the model's, or before its `seq`.
        case wrongCatchUp(view: ViewID, seq: UInt64)
    }

    public mutating func apply(_ snapshot: Snapshot) throws(ApplyError) {
        guard snapshot.session == session else { throw .wrongSession(snapshot.session) }
        displays = snapshot.items.map(ItemDisplay.init)
        state = snapshot.state
        seq = snapshot.seq
        hasMore = snapshot.hasMore
        view = snapshot.view
    }

    /// Brings the copy current in one step: each item it has is replaced, each newer than its last is appended (ids rise in
    /// conversation order within a view), and an older one it never loaded is skipped (loading earlier items fetches it
    /// as it is). Then the state and `seq`.
    public mutating func apply(_ catchUp: CatchUp) throws(ApplyError) {
        guard catchUp.session == session else { throw .wrongSession(catchUp.session) }
        guard catchUp.view == view, catchUp.seq >= seq else {
            throw .wrongCatchUp(view: catchUp.view, seq: catchUp.seq)
        }
        var positions = Dictionary(displays.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { _, last in last })
        for item in catchUp.items {
            if let index = positions[item.id] {
                displays[index] = ItemDisplay(item, previous: displays[index])
            } else if item.id > displays.last?.id ?? 0 {
                positions[item.id] = displays.count
                displays.append(ItemDisplay(item))
            }
        }
        state = catchUp.state
        seq = catchUp.seq
    }

    public mutating func apply(_ line: ChangeLine) throws(ApplyError) {
        guard line.session == session else { throw .wrongSession(line.session) }
        guard line.seq == seq + 1 else { throw .gap(expected: seq + 1, got: line.seq) }
        seq = line.seq
        switch line.change {
        case .append(let item):
            displays.append(ItemDisplay(item))
        case .replace(let item):
            guard let index = displays.lastIndex(where: { $0.id == item.id }) else { throw .unknownItem(item.id) }
            displays[index] = ItemDisplay(item, previous: displays[index])
        case .delta(let id, let index, let field, let text):
            guard let position = displays.lastIndex(where: { $0.id == id }),
                case .assistant(var message, _, _) = displays[position]
            else { throw .unknownItem(id) }
            while message.content.count <= index { message.content.append(.null) }
            let key =
                switch field {
                case .text: "text"
                case .thinking: "thinking"
                }
            var block: [String: JSON] =
                switch message.content[index] {
                case .object(let map): map
                case .null, .bool, .integer, .number, .string, .array: ["type": .string(key)]
                }
            block[key] = .string((block[key]?.string ?? "") + text)
            message.content[index] = .object(block)
            displays[position] = ItemDisplay(.assistant(message), previous: displays[position])
        case .state(let newState):
            state = newState
        case .reset:
            displays = []
            view = nil
        }
    }

    /// Older items from `conversation.history`, prepended.
    public mutating func prepend(_ page: ConversationHistory) {
        let known = Set(displays.map(\.id))
        displays.insert(contentsOf: page.items.filter { !known.contains($0.id) }.map(ItemDisplay.init), at: 0)
        hasMore = page.hasMore
    }

    /// The tool items of an assistant item, in order.
    public func tools(of message: ItemID) -> [ToolItem] {
        displays.compactMap { display in
            switch display {
            case .tool(let tool, _, _) where tool.message == message: tool
            case .user, .assistant, .tool, .summary, .notice, .other: nil
            }
        }
    }
}
