import Foundation

// Lines the daemon sends on a `view` connection: snapshots, changes, history, replies, the session list.
// Mirrored from the daemon: see `Protocol.swift`.

/// A session view's identity: a `seq` means something only in the view that gave it. A session's view is new whenever its
/// pi starts (a launch, a resume, a daemon restart).
public typealias ViewID = UInt64

/// A copy of a session view: the view it's of, and the last change it has. Sent as `session.watch`'s `from` to be
/// caught up.
public struct ResumePoint: Sendable, Hashable {
    public let view: ViewID
    public let seq: UInt64

    public init(view: ViewID, seq: UInt64) {
        self.view = view
        self.seq = seq
    }
}

public struct Snapshot: Codable, Sendable, Hashable {
    public let session: SessionKey
    public let view: ViewID
    public let seq: UInt64
    public let items: [Item]
    public let hasMore: Bool
    /// Absent until the daemon has published the session's state.
    public let state: ViewState?

    enum CodingKeys: String, CodingKey {
        case session, view, seq, items, state
        case hasMore = "has_more"
    }
}

/// What a watcher coming back with a copy of the view gets instead of the changes it missed: the items changed since its
/// `seq`, in their final form and in conversation order, and the state now. `seq` is the view's now.
public struct CatchUp: Codable, Sendable, Hashable {
    public let session: SessionKey
    public let view: ViewID
    public let seq: UInt64
    public let items: [Item]
    public let state: ViewState?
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

/// A page of a conversation's older items (`conversation.history`): the items before the one asked from, oldest
/// first, and whether older ones remain.
public struct ConversationHistory: Codable, Sendable, Hashable {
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
    /// Sessions under their Epic or parent Task, as the daemon groups them.
    public let groups: [SessionGroup]

    public init(sessions: [SessionEntry], drafts: [Draft], groups: [SessionGroup] = []) {
        self.sessions = sessions
        self.drafts = drafts
        self.groups = groups
    }

    private enum Keys: String, CodingKey { case sessions, drafts, groups }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        sessions = try c.decode([SessionEntry].self, forKey: .sessions)
        drafts = try c.decodeIfPresent([Draft].self, forKey: .drafts) ?? []
        groups = try c.decodeIfPresent([SessionGroup].self, forKey: .groups) ?? []
    }
}

/// Sessions under their parent: an Epic with its Tasks' sessions, or a parent Task with its subtasks'. A parent Task
/// under an Epic is a group nested in the Epic's. The daemon decides membership; the list draws each parent as a larger
/// card holding its children's cards.
public struct SessionGroup: Decodable, Sendable, Hashable, Identifiable {
    public let parent: Parent
    /// The parent's own session, drawn as the group's top card; nil when it has none.
    public let session: SessionKey?
    /// What it holds: its children's sessions, and nested groups.
    public let children: [Child]

    public var id: String { parent.id }

    public init(parent: Parent, session: SessionKey?, children: [Child]) {
        self.parent = parent
        self.session = session
        self.children = children
    }

    /// Every session key in the group, its own first, then each child's in order, nested groups' included.
    public var keys: [SessionKey] {
        (session.map { [$0] } ?? [])
            + children.flatMap { child -> [SessionKey] in
                switch child {
                case .session(let key): [key]
                case .group(let group): group.keys
                }
            }
    }

    public indirect enum Child: Decodable, Sendable, Hashable {
        case session(SessionKey)
        case group(SessionGroup)

        private enum Keys: String, CodingKey { case kind, session, group }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            switch try c.decode(String.self, forKey: .kind) {
            case "session": self = .session(try c.decode(SessionKey.self, forKey: .session))
            case "group": self = .group(try c.decode(SessionGroup.self, forKey: .group))
            case let kind: throw UnknownVariant(kind: "group child", value: kind)
            }
        }
    }

    public struct Parent: Decodable, Sendable, Hashable {
        public let id: String
        public let reference: String?
        public let title: String
        public let kind: Kind

        public init(id: String, reference: String?, title: String, kind: Kind) {
            self.id = id
            self.reference = reference
            self.title = title
            self.kind = kind
        }
    }

    public enum Kind: String, Decodable, Sendable {
        case epic, task
    }
}

/// One line from the daemon on a `view` connection.
public enum Incoming: Sendable, Hashable {
    case reply(Reply)
    case sessions(SessionList)
    case daemon(DaemonState)
    case snapshot(Snapshot)
    case catchUp(CatchUp)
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
        case "catch_up": self = .catchUp(try CatchUp(from: decoder))
        case "change": self = .change(try ChangeLine(from: decoder))
        case "context": self = .context(try ContextLine(from: decoder))
        default: throw UnknownVariant(kind: "line", value: type)
        }
    }
}
