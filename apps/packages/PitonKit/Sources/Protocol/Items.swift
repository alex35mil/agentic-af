import Foundation

// A conversation's items as the session view sends them.
// Mirrored from the daemon: see `Protocol.swift`.

public enum ToolStatus: String, Codable, Sendable {
    case pending
    case running
    case done
    case error
    /// Refused, by the user or a rule.
    case rejected
    /// In flight when the turn was aborted.
    case aborted
}

/// What kind of tool a call is, and what its view needs: the core decides it (`cli/src/session/tool_call.rs`).
public enum ToolKind: Sendable, Hashable {
    /// One line: the path and, once read, how many lines it returned.
    case read(path: String, lines: Int?)
    case bash(command: String)
    /// The change is a diff, fetched with `session.tool_diff`.
    case edit(path: String)
    case write(path: String)
    /// The script and the calls it made.
    case codemode(code: String, calls: [NestedCall])
    /// Any other tool: its most telling argument, else its arguments as JSON; nil when it has none.
    case other(input: String?)
}

/// What a call does, as a tool block's collapsed line counts it (`cli/src/session/tool_call.rs`). A `codemode` call is
/// never one: the calls its script made are.
public enum ToolAction: Sendable, Hashable {
    case read
    case ran
    /// A file changed or written, by its name.
    case edited(file: String)
    case searched
    case fetched
    /// An MCP server's tool, by the server, as its name reads ("GitHub").
    case called(server: String)
    /// A review, by its report's signoff: any call whose result declared a review view.
    case reviewed(ReviewSignoff)
    /// Any other tool, by its name.
    case used(tool: String)
}

extension ToolAction: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, file, server, signoff, tool
    }

    private enum Kind: String, Codable {
        case read, ran, edited, searched, fetched, called, reviewed, used
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .read: self = .read
        case .ran: self = .ran
        case .edited: self = .edited(file: try container.decode(String.self, forKey: .file))
        case .searched: self = .searched
        case .fetched: self = .fetched
        case .called: self = .called(server: try container.decode(String.self, forKey: .server))
        case .reviewed: self = .reviewed(try container.decode(ReviewSignoff.self, forKey: .signoff))
        case .used: self = .used(tool: try container.decode(String.self, forKey: .tool))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .read: try container.encode(Kind.read, forKey: .type)
        case .ran: try container.encode(Kind.ran, forKey: .type)
        case .edited(let file):
            try container.encode(Kind.edited, forKey: .type)
            try container.encode(file, forKey: .file)
        case .searched: try container.encode(Kind.searched, forKey: .type)
        case .fetched: try container.encode(Kind.fetched, forKey: .type)
        case .called(let server):
            try container.encode(Kind.called, forKey: .type)
            try container.encode(server, forKey: .server)
        case .reviewed(let signoff):
            try container.encode(Kind.reviewed, forKey: .type)
            try container.encode(signoff, forKey: .signoff)
        case .used(let tool):
            try container.encode(Kind.used, forKey: .type)
            try container.encode(tool, forKey: .tool)
        }
    }
}

/// A call a `codemode` script made.
public struct NestedCall: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable {
        case running, done, error, cancelled, rejected, aborted
    }

    public let name: String
    /// Its arguments as compact JSON, cut short.
    public let args: String
    public let status: Status
    public let durationMS: Int?
    public let error: String?
    /// The view its result declared (a review's report), which its script carried: pi keeps no nested call's result.
    public let view: ToolView?

    public init(name: String, args: String, status: Status, durationMS: Int?, error: String?, view: ToolView?) {
        self.name = name
        self.args = args
        self.status = status
        self.durationMS = durationMS
        self.error = error
        self.view = view
    }

    enum CodingKeys: String, CodingKey {
        case name, args, status, error, view
        case durationMS = "duration_ms"
    }
}

/// A view a tool declared in its result, which the core validated (`cli/src/session/tool_view.rs`): drawn in place of the
/// call's kind.
public enum ToolView: Sendable, Hashable {
    /// A review's report: its findings and signoff.
    case review(findings: [ReviewFinding], signoff: ReviewSignoff)
}

public struct ReviewFinding: Codable, Sendable, Hashable {
    public enum Severity: String, Codable, Sendable {
        case blocking, note
    }

    public let id: String
    public let title: String
    public let severity: Severity
    public let problem: String
    public let useCase: String
    public let impact: String
    public let resolution: String
    /// The decision only the user can make, when there is one.
    public let userDecision: String?

    enum CodingKeys: String, CodingKey {
        case id, title, severity, problem, impact, resolution
        case useCase = "use_case"
        case userDecision = "user_decision"
    }
}

public enum ReviewSignoff: String, Codable, Sendable {
    case approved, blocked
}

extension ToolView: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, findings, signoff
    }

    private enum Kind: String, Codable {
        case review
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .review:
            self = .review(
                findings: try container.decode([ReviewFinding].self, forKey: .findings),
                signoff: try container.decode(ReviewSignoff.self, forKey: .signoff))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .review(let findings, let signoff):
            try container.encode(Kind.review, forKey: .type)
            try container.encode(findings, forKey: .findings)
            try container.encode(signoff, forKey: .signoff)
        }
    }
}

extension ToolKind: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, path, lines, command, code, calls, input
    }

    private enum Kind: String, Codable {
        case read, bash, edit, write, codemode, other
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .read:
            self = .read(
                path: try container.decode(String.self, forKey: .path),
                lines: try container.decodeIfPresent(Int.self, forKey: .lines))
        case .bash: self = .bash(command: try container.decode(String.self, forKey: .command))
        case .edit: self = .edit(path: try container.decode(String.self, forKey: .path))
        case .write: self = .write(path: try container.decode(String.self, forKey: .path))
        case .codemode:
            self = .codemode(
                code: try container.decode(String.self, forKey: .code),
                calls: try container.decode([NestedCall].self, forKey: .calls))
        case .other: self = .other(input: try container.decodeIfPresent(String.self, forKey: .input))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .read(let path, let lines):
            try container.encode(Kind.read, forKey: .type)
            try container.encode(path, forKey: .path)
            try container.encodeIfPresent(lines, forKey: .lines)
        case .bash(let command):
            try container.encode(Kind.bash, forKey: .type)
            try container.encode(command, forKey: .command)
        case .edit(let path):
            try container.encode(Kind.edit, forKey: .type)
            try container.encode(path, forKey: .path)
        case .write(let path):
            try container.encode(Kind.write, forKey: .type)
            try container.encode(path, forKey: .path)
        case .codemode(let code, let calls):
            try container.encode(Kind.codemode, forKey: .type)
            try container.encode(code, forKey: .code)
            try container.encode(calls, forKey: .calls)
        case .other(let input):
            try container.encode(Kind.other, forKey: .type)
            try container.encodeIfPresent(input, forKey: .input)
        }
    }
}

/// What a summary summarizes. A compaction carries its tokens, when pi's entry counted them.
public enum SummaryKind: Sendable, Hashable {
    case compaction(CompactionTokens?)
    case branch
}

/// A compaction's tokens: the context's before it, and pi's estimate after it, which only a compaction the core saw end
/// has.
public struct CompactionTokens: Codable, Sendable, Hashable {
    public let before: UInt64
    public let after: UInt64?

    public init(before: UInt64, after: UInt64?) {
        self.before = before
        self.after = after
    }
}

public enum NoticeLevel: String, Codable, Sendable {
    case info
    case warning
    case error
}

/// How a message is queued: a steer at the next turn boundary, a follow-up when the run would stop.
public enum Delivery: String, Codable, Sendable, Hashable {
    case steer
    case followUp = "follow_up"
}

public struct UserItem: Codable, Sendable, Hashable {
    public let id: ItemID
    public let timestamp: Int64?
    /// pi's content: a string or content blocks.
    public let content: JSON
    /// How it was queued, when the core saw it delivered from the queue (it can't tell after pi or the daemon restarts).
    public let delivery: Delivery?

    public var blocks: [ContentBlock] { ContentBlock.blocks(of: content) }
}

public struct AssistantItem: Codable, Sendable, Hashable {
    public let id: ItemID
    public let timestamp: Int64?
    /// pi's content blocks (`text`, `thinking`, `toolCall`).
    public var content: [JSON]
    public var streaming: Bool
    public let stopReason: String?
    public let error: String?
    public let model: String?

    enum CodingKeys: String, CodingKey {
        case id, timestamp, content, streaming, error, model
        case stopReason = "stop_reason"
    }

    public var blocks: [ContentBlock] { content.map(ContentBlock.init) }

    /// The `text` blocks, joined.
    public var text: String { blocks.text(separator: "\n\n") }
}

public struct ToolItem: Codable, Sendable, Hashable {
    public let id: ItemID
    public let callID: String
    /// The assistant item that made the call.
    public let message: ItemID?
    public let name: String
    public let kind: ToolKind
    /// A view the tool declared, drawn in place of its kind.
    public let view: ToolView?
    public let status: ToolStatus
    /// The tail of the output's text; `truncated` when there's more (`session.tool_output`).
    public let preview: String?
    public let truncated: Bool
    /// When it started (Unix milliseconds) and how long it ran, when the core knows.
    public let startedAt: Int64?
    public let durationMS: Int64?
    /// Its result in a few words, once it ended ("42 lines", "exit 2", "+3 −1"): the core's.
    public let summary: String?
    /// What it does, as a tool block's collapsed line counts it: the core's. One action for most calls, the calls a
    /// `codemode` script made for it.
    public let actions: [ToolAction]

    enum CodingKeys: String, CodingKey {
        case id, message, name, kind, view, status, preview, truncated, summary, actions
        case callID = "call_id"
        case startedAt = "started_at"
        case durationMS = "duration_ms"
    }
}

public struct SummaryItem: Codable, Sendable, Hashable {
    public let id: ItemID
    public let kind: SummaryKind
    public let text: String

    public init(id: ItemID, kind: SummaryKind, text: String) {
        self.id = id
        self.kind = kind
        self.text = text
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, tokens, text
    }

    private enum Kind: String, Codable {
        case compaction, branch
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(ItemID.self, forKey: .id)
        text = try c.decode(String.self, forKey: .text)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .compaction: kind = .compaction(try c.decodeIfPresent(CompactionTokens.self, forKey: .tokens))
        case .branch: kind = .branch
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(text, forKey: .text)
        switch kind {
        case .compaction(let tokens):
            try c.encode(Kind.compaction, forKey: .kind)
            try c.encodeIfPresent(tokens, forKey: .tokens)
        case .branch:
            try c.encode(Kind.branch, forKey: .kind)
        }
    }
}

public struct NoticeItem: Codable, Sendable, Hashable {
    public let id: ItemID
    public let level: NoticeLevel
    public let text: String
}

/// How a run ended.
public enum RunOutcome: String, Codable, Sendable {
    case done, aborted, failed
}

/// A run's end, as the core words it: "Cooked in 1m 3s", "Aborted", "Failed".
public struct RunItem: Codable, Sendable, Hashable {
    public let id: ItemID
    public let outcome: RunOutcome
    public let text: String
}

public struct OtherItem: Codable, Sendable, Hashable {
    public let id: ItemID
    public let role: String
    public let timestamp: Int64?
    public let message: JSON
}

public enum Item: Sendable, Hashable, Identifiable {
    case user(UserItem)
    case assistant(AssistantItem)
    case tool(ToolItem)
    case summary(SummaryItem)
    case notice(NoticeItem)
    case run(RunItem)
    case other(OtherItem)

    public var id: ItemID {
        switch self {
        case .user(let i): i.id
        case .assistant(let i): i.id
        case .tool(let i): i.id
        case .summary(let i): i.id
        case .notice(let i): i.id
        case .run(let i): i.id
        case .other(let i): i.id
        }
    }
}

/// A `type` the client doesn't know: the daemon is newer. Fail loudly rather than drop data.
public struct UnknownVariant: Error, CustomStringConvertible {
    public let kind: String
    public let value: String
    public var description: String { "unknown \(kind) \(value): the daemon speaks a newer protocol" }
}

extension Item: Codable {
    private enum TypeKey: String, CodingKey { case type }

    public init(from decoder: Decoder) throws {
        let type = try decoder.container(keyedBy: TypeKey.self).decode(String.self, forKey: .type)
        switch type {
        case "user": self = .user(try UserItem(from: decoder))
        case "assistant": self = .assistant(try AssistantItem(from: decoder))
        case "tool": self = .tool(try ToolItem(from: decoder))
        case "summary": self = .summary(try SummaryItem(from: decoder))
        case "notice": self = .notice(try NoticeItem(from: decoder))
        case "run": self = .run(try RunItem(from: decoder))
        case "other": self = .other(try OtherItem(from: decoder))
        default: throw UnknownVariant(kind: "item", value: type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: TypeKey.self)
        switch self {
        case .user(let i):
            try container.encode("user", forKey: .type)
            try i.encode(to: encoder)
        case .assistant(let i):
            try container.encode("assistant", forKey: .type)
            try i.encode(to: encoder)
        case .tool(let i):
            try container.encode("tool", forKey: .type)
            try i.encode(to: encoder)
        case .summary(let i):
            try container.encode("summary", forKey: .type)
            try i.encode(to: encoder)
        case .notice(let i):
            try container.encode("notice", forKey: .type)
            try i.encode(to: encoder)
        case .run(let i):
            try container.encode("run", forKey: .type)
            try i.encode(to: encoder)
        case .other(let i):
            try container.encode("other", forKey: .type)
            try i.encode(to: encoder)
        }
    }
}
