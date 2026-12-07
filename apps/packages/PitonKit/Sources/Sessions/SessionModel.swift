import Foundation

/// One session's view as a client sees it: apply the daemon's snapshot, then its changes in order.
public struct SessionModel: Sendable, Hashable {
    public let session: SessionKey
    /// The items, oldest first, each with what the conversation shows of it: worked out here when the item changes, so a view
    /// redrawing does none of it.
    public private(set) var displays: [ItemDisplay] = []
    public var items: [Item] { displays.map(\.item) }
    public private(set) var state: ViewState?
    /// The last applied `seq`; send it as `from` when re-watching after a drop.
    public private(set) var seq: UInt64 = 0
    public private(set) var hasMore = false
    /// Set by a `reset` until the next snapshot: the items are stale.
    public private(set) var awaitingSnapshot = true

    public init(session: SessionKey) {
        self.session = session
    }

    public enum ApplyError: Error, Equatable {
        /// A change arrived out of order; re-watch from `seq` (or without `from`).
        case gap(expected: UInt64, got: UInt64)
        /// A change references an item the model doesn't have.
        case unknownItem(ItemID)
        case wrongSession(SessionKey)
    }

    public mutating func apply(_ snapshot: Snapshot) throws(ApplyError) {
        guard snapshot.session == session else { throw .wrongSession(snapshot.session) }
        displays = snapshot.items.map(ItemDisplay.init)
        state = snapshot.state
        seq = snapshot.seq
        hasMore = snapshot.hasMore
        awaitingSnapshot = false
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
            displays[index] = ItemDisplay(item)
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
            displays[position] = ItemDisplay(.assistant(message))
        case .state(let newState):
            state = newState
        case .reset:
            displays = []
            awaitingSnapshot = true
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
