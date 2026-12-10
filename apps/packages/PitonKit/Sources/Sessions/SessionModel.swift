import Foundation

/// One session's view as a client sees it: apply the daemon's snapshot, then its changes in order. A model kept from
/// earlier (a dropped connection, a session watched again) is brought current by a catch-up.
public struct SessionModel: Sendable, Hashable {
    public let session: SessionKey
    /// The items, oldest first, each with what the conversation shows of it: worked out here when the item changes, so a view
    /// redrawing does none of it.
    public private(set) var displays: [ItemDisplay] = []
    public var items: [Item] { displays.map(\.item) }
    /// What the conversation draws: the items, with each run of consecutive tool calls as one block. Kept current with
    /// `displays` (`ConversationEntry`).
    public private(set) var entries: [ConversationEntry] = [] {
        didSet { turnCopies = entries.turnCopies(running: state?.run != nil) }
    }
    /// Where each settled turn offers a copy of its last agent message (`[ConversationEntry].turnCopies`), kept with
    /// `entries` and the run: a turn still running offers none.
    public private(set) var turnCopies: [ItemID: TurnCopy] = [:]
    public private(set) var state: ViewState? {
        didSet {
            if (oldValue?.run != nil) != (state?.run != nil) {
                turnCopies = entries.turnCopies(running: state?.run != nil)
            }
            if oldValue?.queue != state?.queue { queuedMarkdown = Self.markdown(state?.queue, kept: queuedMarkdown) }
        }
    }
    /// Each queued message's text as Markdown, each newline a line break as in a user's message (`UserDisplay`): worked
    /// out when the queue changes, not as a view redraws.
    public private(set) var queuedMarkdown: [QueuedMessageID: MarkdownDocument] = [:]

    private static func markdown(_ queue: Queue?, kept: [QueuedMessageID: MarkdownDocument]) -> [QueuedMessageID:
        MarkdownDocument]
    {
        var documents: [QueuedMessageID: MarkdownDocument] = [:]
        for message in queue?.messages ?? [] where !message.text.isEmpty {
            documents[message.id] = MarkdownDocument(
                message.text, streaming: false, breaks: .hard, reusing: kept[message.id])
        }
        return documents
    }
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
        regroup()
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
        regroup()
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
            regroup()
        case .replace(let item):
            guard let index = displays.lastIndex(where: { $0.id == item.id }) else { throw .unknownItem(item.id) }
            update(at: index, ItemDisplay(item, previous: displays[index]))
        case .delta(let id, let index, let field, let text):
            guard let position = displays.lastIndex(where: { $0.id == id }),
                case .assistant(let display) = displays[position]
            else { throw .unknownItem(id) }
            var message = display.item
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
            update(at: position, ItemDisplay(.assistant(message), previous: displays[position]))
        case .state(let newState):
            state = newState
        case .reset:
            displays = []
            entries = []
            view = nil
        }
    }

    /// Groups every item again, keeping each block's id.
    private mutating func regroup() {
        entries = ConversationEntry.group(displays, keeping: entries)
    }

    /// One item changed: its entry is updated in place when it groups as before, else everything is grouped again.
    private mutating func update(at index: Int, _ display: ItemDisplay) {
        displays[index] = display
        if let updated = ConversationEntry.updating(entries, with: display) {
            entries = updated
        } else {
            regroup()
        }
    }

    /// Older items from `conversation.history`, prepended.
    public mutating func prepend(_ page: ConversationHistory) {
        let known = Set(displays.map(\.id))
        displays.insert(contentsOf: page.items.filter { !known.contains($0.id) }.map(ItemDisplay.init), at: 0)
        regroup()
        hasMore = page.hasMore
    }

    /// Where a saved spot's item is: in an entry that's loaded, older than the first loaded item (an earlier page may have
    /// it), or not to be found (another view's, or not in this one).
    public func locate(_ saved: SavedSpot) -> SpotLookup {
        guard saved.view == view else { return .missing }
        if let entry = entries.entry(holding: saved.spot.entry) { return .found(entry) }
        guard let first = displays.first?.id, saved.spot.entry < first else { return .missing }
        return .older
    }

    /// The tool items of an assistant item, in order.
    public func tools(of message: ItemID) -> [ToolItem] {
        displays.compactMap { display in
            switch display {
            case .tool(let tool) where tool.item.message == message: tool.item
            case .user, .assistant, .tool, .summary, .notice, .run, .other: nil
            }
        }
    }
}
