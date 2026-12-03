import Foundation

// A conversation's items as the session view sends them.
// Mirrored from the daemon: see `Protocol.swift`.

public enum ToolStatus: String, Codable, Sendable {
    case pending
    case running
    case done
    case error
}

public enum SummaryKind: String, Codable, Sendable {
    case compaction
    case branch
}

public enum NoticeLevel: String, Codable, Sendable {
    case info
    case warning
    case error
}

public struct UserItem: Codable, Sendable, Hashable {
    public let id: ItemID
    public let timestamp: Int64?
    /// pi's content: a string or content blocks.
    public let content: JSON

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

    /// What the message is doing now.
    public enum Activity: Sendable, Hashable {
        /// Streaming, and the newest block is thinking.
        case thinking
        /// Streaming text or a tool call (or nothing yet).
        case responding
        case finished
    }

    public var blocks: [ContentBlock] { content.map(ContentBlock.init) }

    public var activity: Activity {
        guard streaming else { return .finished }
        // Blocks not started yet are null placeholders.
        let newest = content.last { block in
            switch block {
            case .object: true
            case .null, .bool, .integer, .number, .string, .array: false
            }
        }
        switch newest.map(ContentBlock.init) {
        case .thinking?: return .thinking
        case .text?, .toolCall?, .image?, .other?, nil: return .responding
        }
    }

    /// The `text` blocks, joined.
    public var text: String { blocks.text(separator: "\n\n") }
}

public struct ToolItem: Codable, Sendable, Hashable {
    public let id: ItemID
    public let callID: String
    /// The assistant item that made the call.
    public let message: ItemID?
    public let name: String
    public let args: JSON
    public let status: ToolStatus
    /// The tail of the output's text; `truncated` when there's more (`session.tool_output`).
    public let preview: String?
    public let truncated: Bool

    enum CodingKeys: String, CodingKey {
        case id, message, name, args, status, preview, truncated
        case callID = "call_id"
    }
}

public struct SummaryItem: Codable, Sendable, Hashable {
    public let id: ItemID
    public let kind: SummaryKind
    public let text: String
}

public struct NoticeItem: Codable, Sendable, Hashable {
    public let id: ItemID
    public let level: NoticeLevel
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
    case other(OtherItem)

    public var id: ItemID {
        switch self {
        case .user(let i): i.id
        case .assistant(let i): i.id
        case .tool(let i): i.id
        case .summary(let i): i.id
        case .notice(let i): i.id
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
        case .other(let i):
            try container.encode("other", forKey: .type)
            try i.encode(to: encoder)
        }
    }
}
