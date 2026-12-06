import Foundation

// Lines the daemon sends on a `view` connection: snapshots, changes, history, replies, the session list.
// Mirrored from the daemon: see `Protocol.swift`.

public struct Snapshot: Codable, Sendable, Hashable {
    public let session: SessionKey
    public let seq: UInt64
    public let items: [Item]
    public let hasMore: Bool
    /// Absent until the daemon has published the session's state.
    public let state: ViewState?

    enum CodingKeys: String, CodingKey {
        case session, seq, items, state
        case hasMore = "has_more"
    }
}

public struct ChangeLine: Codable, Sendable, Hashable {
    public let session: SessionKey
    public let seq: UInt64
    public let change: Change
}

/// The daemon's id for an image in a session. Items and tool outputs carry `{"type": "image", "image": <id>,
/// "mime_type"}` instead of image data; `session.image` returns the data.
public typealias ImageID = UInt64

/// An image's data (`session.image`).
public struct ImageData: Codable, Sendable, Hashable {
    public let mimeType: String?
    /// pi's base64 data.
    public let data: String

    enum CodingKeys: String, CodingKey {
        case data
        case mimeType = "mime_type"
    }

    /// The decoded bytes; nil when the data isn't valid base64.
    public var bytes: Data? { Data(base64Encoded: data) }
}

public struct History: Codable, Sendable, Hashable {
    public let items: [Item]
    public let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case items
        case hasMore = "has_more"
    }
}

/// A request id: the client sends strings; replies echo whatever was sent.
public enum RequestID: Sendable, Hashable, Codable {
    case string(String)
    case number(Int64)

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let n = try? c.decode(Int64.self) {
            self = .number(n)
        } else {
            self = .string(try c.decode(String.self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        }
    }
}

public enum Reply: Sendable, Hashable {
    case ok(id: RequestID, data: JSON)
    case failed(id: RequestID, error: String)

    public var id: RequestID {
        switch self {
        case .ok(let id, _), .failed(let id, _): id
        }
    }
}

/// The session list: every session, and the drafts of sessions not created yet (newest first).
public struct SessionList: Decodable, Sendable, Hashable {
    public let sessions: [SessionEntry]
    public let drafts: [Draft]

    public init(sessions: [SessionEntry], drafts: [Draft]) {
        self.sessions = sessions
        self.drafts = drafts
    }

    private enum Keys: String, CodingKey { case sessions, drafts }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        sessions = try c.decode([SessionEntry].self, forKey: .sessions)
        drafts = try c.decodeIfPresent([Draft].self, forKey: .drafts) ?? []
    }
}

/// One line from the daemon on a `view` connection.
public enum Incoming: Sendable, Hashable {
    case reply(Reply)
    case sessions(SessionList)
    case daemon(DaemonState)
    case snapshot(Snapshot)
    case change(ChangeLine)
    case context(ContextLine)
}

extension Incoming: Decodable {
    private enum Keys: String, CodingKey { case type, id, ok, data, error, sessions, state }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "reply":
            let id = try c.decode(RequestID.self, forKey: .id)
            if try c.decode(Bool.self, forKey: .ok) {
                self = .reply(.ok(id: id, data: try c.decodeIfPresent(JSON.self, forKey: .data) ?? .null))
            } else {
                self = .reply(.failed(id: id, error: try c.decode(String.self, forKey: .error)))
            }
        case "sessions": self = .sessions(try SessionList(from: decoder))
        case "daemon": self = .daemon(try c.decode(DaemonState.self, forKey: .state))
        case "snapshot": self = .snapshot(try Snapshot(from: decoder))
        case "change": self = .change(try ChangeLine(from: decoder))
        case "context": self = .context(try ContextLine(from: decoder))
        default: throw UnknownVariant(kind: "line", value: type)
        }
    }
}
