import Foundation

/// What the conversation draws, in order: one item, or a run of consecutive tool calls drawn as one block. `SessionModel`
/// keeps them current as its items change, so a view only reads them.
///
/// A run is every tool call between two items that show something of their own. An agent message with no text and no
/// error (one that only calls tools, or hasn't written yet) shows nothing of its own, so it joins the run around it
/// instead of breaking it; a run shows what the newest such message is doing.
public enum ConversationEntry: Sendable, Hashable, Identifiable {
    case user(UserDisplay)
    case assistant(AssistantDisplay)
    case tools(ToolRun)
    case summary(SummaryItem)
    case notice(NoticeItem)
    /// A run's end: "Cooked in 1m 3s".
    case run(RunItem)
    case other(OtherItem)

    public var id: ItemID {
        switch self {
        case .user(let display): display.id
        case .assistant(let display): display.id
        case .tools(let run): run.id
        case .summary(let item): item.id
        case .notice(let item): item.id
        case .run(let item): item.id
        case .other(let item): item.id
        }
    }
}

/// Consecutive tool calls, and the silent agent messages among them (`AssistantDisplay.silent`).
public struct ToolRun: Sendable, Hashable, Identifiable {
    /// One of its calls' ids, kept while the run grows, merges, or gains earlier calls (`ConversationEntry.group`), so
    /// whatever a view keeps for the block (whether it's expanded) stays with it.
    public let id: ItemID
    /// The calls, oldest first; never empty.
    public private(set) var calls: [ToolDisplay]
    /// The silent agent messages it took in, oldest first.
    public private(set) var messages: [ItemID]
    /// How many calls failed.
    public private(set) var failed: Int
    /// The call it shows collapsed: the newest one pending or running, else the last.
    public private(set) var current: ToolDisplay
    /// Where it stands: a call running, or every call ended (finished, or stopped by an abort).
    public private(set) var progress: ToolRunProgress

    init(id: ItemID, calls: [ToolDisplay], messages: [AssistantDisplay]) {
        self.id = id
        self.calls = calls
        self.messages = messages.map(\.id)
        failed = 0
        current = calls[calls.count - 1]
        progress = .running(started: nil)
        summarize()
    }

    /// Whether `item` is one of its calls or messages.
    func holds(_ item: ItemID) -> Bool {
        calls.contains { $0.id == item } || messages.contains(item)
    }

    /// One of its calls changed.
    mutating func replace(_ call: ToolDisplay) {
        guard let index = calls.lastIndex(where: { $0.id == call.id }) else { return }
        calls[index] = call
        summarize()
    }

    private mutating func summarize() {
        failed = calls.count { call in
            switch call.item.status {
            case .error: true
            case .pending, .running, .done, .rejected, .aborted: false
            }
        }
        current =
            calls.last { call in
                switch call.item.status {
                case .pending, .running: true
                case .done, .error, .rejected, .aborted: false
                }
            } ?? calls[calls.count - 1]
        progress = ToolRunProgress(calls: calls, current: current)
    }
}

/// A tool block's state, from its calls' statuses and actions.
public enum ToolRunProgress: Sendable, Hashable {
    /// Its current call is pending or running; `started` is when that call started (Unix ms), when known.
    case running(started: Int64?)
    /// Every call ended, the last as it should: what they did (`ToolRunSummary`).
    case finished(ToolRunSummary)
    /// Every call ended, the last aborted: the run was stopped, after what they did.
    case stopped(ToolRunSummary)

    init(calls: [ToolDisplay], current: ToolDisplay) {
        switch current.item.status {
        case .pending, .running:
            self = .running(started: current.item.startedAt)
            return
        case .done, .error, .rejected, .aborted: break
        }
        let summary = ToolRunSummary(calls)
        switch calls[calls.count - 1].item.status {
        case .aborted: self = .stopped(summary)
        case .pending, .running, .done, .error, .rejected: self = .finished(summary)
        }
    }
}

/// A settled turn's copy of its last agent message's text: which message.
public struct TurnCopy: Sendable, Hashable {
    public let message: ItemID
}

/// What a block's calls did, as its collapsed line says it: "Read 4 files · Ran 3 commands · Called GitHub 5 times ·
/// Edited view.rs, runs.rs · Used publish_plan". One clause per kind of action, in the order each first appears. Edits
/// and other tools are named (the first few, then how many more): edits are what a reader reviews, and a tool's name says
/// more than a count. Reads, commands, searches, fetches, and each MCP server's calls are counted; reviews say their
/// signoff. With them, the time its calls took together, when any call's time is known.
public struct ToolRunSummary: Sendable, Hashable {
    public let clauses: [String]
    /// The sum of its calls' times (ms); nil when no call has one.
    public let duration: Int64?

    /// Names listed before the rest is counted.
    static let named = 3

    init(_ calls: [ToolDisplay]) {
        let known = calls.compactMap(\.item.durationMS)
        duration = known.isEmpty ? nil : known.reduce(0, +)
        let actions = calls.flatMap(\.item.actions)
        enum Key: Hashable {
            case read, ran, edited, searched, fetched, reviewed, used
            case called(String)
        }
        var order: [Key] = []
        var counts: [Key: Int] = [:]
        var files: [String] = []
        var tools: [String] = []
        var signoffs: [ReviewSignoff?] = []
        for action in actions {
            let key: Key
            switch action {
            case .read: key = .read
            case .ran: key = .ran
            case .edited(let file):
                if !files.contains(file) { files.append(file) }
                key = .edited
            case .searched: key = .searched
            case .fetched: key = .fetched
            case .called(let server): key = .called(server)
            case .reviewed(let signoff):
                signoffs.append(signoff)
                key = .reviewed
            case .used(let tool):
                if !tools.contains(tool) { tools.append(tool) }
                key = .used
            }
            if counts[key] == nil { order.append(key) }
            counts[key, default: 0] += 1
        }
        func times(_ count: Int) -> String { count == 1 ? "" : " \(count) times" }
        func names(_ list: [String]) -> String {
            let shown = list.prefix(Self.named).joined(separator: ", ")
            let more = list.count - Self.named
            return more > 0 ? "\(shown) +\(more) more" : shown
        }
        clauses = order.map { key in
            let count = counts[key] ?? 0
            switch key {
            case .read: return count == 1 ? "Read 1 file" : "Read \(count) files"
            case .ran: return count == 1 ? "Ran 1 command" : "Ran \(count) commands"
            case .edited: return "Edited \(names(files))"
            case .searched: return "Searched the web\(times(count))"
            case .fetched: return count == 1 ? "Fetched 1 page" : "Fetched \(count) pages"
            case .called(let server): return "Called \(server)\(times(count))"
            case .reviewed:
                // The last review's signoff: what the reviews came to.
                switch signoffs.last ?? nil {
                case .approved?: return "Review: approved"
                case .blocked?: return "Review: blocked"
                case nil: return count == 1 ? "Reviewed" : "Reviewed \(count) times"
                }
            case .used: return "Used \(names(tools))"
            }
        }
    }

    /// The line: its clauses joined.
    public var text: String { clauses.joined(separator: " · ") }
}

extension [ConversationEntry] {
    /// The id of the entry that holds `item`: the item's own, or a run's that has it among its calls or messages. A run's
    /// id can change when items are grouped anew (a snapshot keeps nothing from before), its calls' ids don't.
    public func entry(holding item: ItemID) -> ItemID? {
        last { entry in
            switch entry {
            case .tools(let run): run.id == item || run.holds(item)
            case .user, .assistant, .summary, .notice, .run, .other: entry.id == item
            }
        }?.id
    }

    /// Where each settled turn offers a copy of its last agent message with text (`turnEnds`), keyed by the entry that
    /// shows it: the run's line right after the message, when there is one (the turn's footer: the copy beside "Cooked in
    /// 1m 3s"), else the message itself. While a run is on (`running`), the latest turn isn't settled and offers none: its
    /// last message so far may not be its last.
    func turnCopies(running: Bool) -> [ItemID: TurnCopy] {
        let ends = turnEnds
        // While a run is on, the turn after the last user message is open: nothing from there on.
        let settledEnd: Int =
            running
            ? (lastIndex { entry in
                switch entry {
                case .user: true
                case .assistant, .tools, .summary, .notice, .run, .other: false
                }
            } ?? 0) : count
        var copies: [ItemID: TurnCopy] = [:]
        for index in 0..<settledEnd {
            guard case .assistant(let message) = self[index], ends.contains(message.id), message.markdown != nil else {
                continue
            }
            let shownOn =
                if index + 1 < count, case .run(let run) = self[index + 1] { run.id } else { message.id }
            copies[shownOn] = TurnCopy(message: message.id)
        }
        return copies
    }

    /// The agent messages that end a turn: each the last agent message (with something of its own) before the next user
    /// message, or before the end.
    var turnEnds: Set<ItemID> {
        var ends: Set<ItemID> = []
        var open = true
        for entry in reversed() {
            switch entry {
            case .user: open = true
            case .assistant(let message):
                if open { ends.insert(message.id) }
                open = false
            case .tools, .summary, .notice, .run, .other: break
            }
        }
        return ends
    }

    /// The agent's responses in the latest turn, oldest first: the agent messages after the last user message. A silent
    /// message is part of a tool block, so it isn't one.
    public var latestResponses: [ItemID] {
        var responses: [ItemID] = []
        for entry in reversed() {
            switch entry {
            case .user: return responses.reversed()
            case .assistant(let message): responses.append(message.id)
            case .tools, .summary, .notice, .run, .other: break
            }
        }
        return responses.reversed()
    }
}

extension ConversationEntry {
    /// The entries for `displays`, oldest first. A run takes the id of the earliest run in `previous` whose id is one of
    /// its own calls, else its first call's: appended calls, earlier calls from a history page, and two runs merging keep
    /// a block's id, and since each id is one of the run's own calls, no two runs share one.
    static func group(_ displays: [ItemDisplay], keeping previous: [ConversationEntry]) -> [ConversationEntry] {
        var earlier: [ItemID: Int] = [:]
        for case .tools(let run) in previous { earlier[run.id] = earlier.count }

        var entries: [ConversationEntry] = []
        var calls: [ToolDisplay] = []
        var messages: [AssistantDisplay] = []

        func close() {
            if calls.isEmpty {
                // Silent messages with no call after them stand alone.
                entries.append(contentsOf: messages.map(ConversationEntry.assistant))
            } else {
                let kept = calls.compactMap { call in earlier[call.id].map { (call.id, $0) } }.min { $0.1 < $1.1 }
                entries.append(.tools(ToolRun(id: kept?.0 ?? calls[0].id, calls: calls, messages: messages)))
            }
            calls = []
            messages = []
        }

        for display in displays {
            switch display {
            case .tool(let call):
                calls.append(call)
            case .assistant(let message) where message.silent:
                messages.append(message)
            case .assistant(let message):
                close()
                entries.append(.assistant(message))
            case .user(let user):
                close()
                entries.append(.user(user))
            case .summary(let item):
                close()
                entries.append(.summary(item))
            case .notice(let item):
                close()
                entries.append(.notice(item))
            case .run(let item):
                close()
                entries.append(.run(item))
            case .other(let item):
                close()
                entries.append(.other(item))
            }
        }
        close()
        return entries
    }

    /// `entries` with one item's new display in place, when it groups as it did (an item of the same kind, and an agent
    /// message as silent as before); nil when the entries must be grouped again. The entry is looked for from the end, where streaming happens.
    static func updating(_ entries: [ConversationEntry], with display: ItemDisplay) -> [ConversationEntry]? {
        let id = display.id
        guard
            let index = entries.lastIndex(where: { entry in
                switch entry {
                case .tools(let run): run.holds(id)
                case .user, .assistant, .summary, .notice, .run, .other: entry.id == id
                }
            })
        else { return nil }
        var entries = entries
        switch (entries[index], display) {
        case (.tools(var run), .tool(let call)):
            run.replace(call)
            entries[index] = .tools(run)
        // A silent message changing inside a run (thinking, starting a call) changes nothing the run shows.
        case (.tools, .assistant(let message)) where message.silent:
            break
        // A silent message standing alone stays alone while it's silent; one with text keeps its text.
        case (.assistant(let old), .assistant(let message)) where old.silent == message.silent:
            entries[index] = .assistant(message)
        case (.user, .user(let user)):
            entries[index] = .user(user)
        case (.summary, .summary(let item)):
            entries[index] = .summary(item)
        case (.notice, .notice(let item)):
            entries[index] = .notice(item)
        case (.run, .run(let item)):
            entries[index] = .run(item)
        case (.other, .other(let item)):
            entries[index] = .other(item)
        case (.tools, _), (.assistant, _), (.user, _), (.summary, _), (.notice, _), (.run, _), (.other, _):
            return nil
        }
        return entries
    }
}
