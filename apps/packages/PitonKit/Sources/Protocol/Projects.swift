import Foundation

// Projects and workers as the creation route lists them: favorites, recent projects, a project's history and workers.
// Mirrored from the daemon: see `Protocol.swift`.

/// A project the apps offer: a favorite or a recent one.
public struct ProjectEntry: Decodable, Sendable, Hashable, Identifiable {
    public let path: String
    public let name: String
    /// nil when sessions can start there; else why not.
    public let unavailable: String?

    public var id: String { path }

    /// A project offered as it is: one chosen from the folder tree (the host checks it when it opens).
    public init(path: String, name: String) {
        self.path = path
        self.name = name
        self.unavailable = nil
    }

    private enum Keys: String, CodingKey { case path, name, state, reason }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        path = try c.decode(String.self, forKey: .path)
        name = try c.decode(String.self, forKey: .name)
        switch try c.decode(String.self, forKey: .state) {
        case "available": unavailable = nil
        case "unavailable": unavailable = try c.decode(String.self, forKey: .reason)
        case let state: throw UnknownVariant(kind: "project state", value: state)
        }
    }
}

/// A project chosen for a new session: the repository's trust question first, or what the flow does next.
public enum ProjectOpen: Sendable, Hashable, Decodable {
    case trustNeeded(TrustNeeded)
    case ready(OpenedProject)

    private enum Keys: String, CodingKey { case state, needed, project }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .state) {
        case "trust_needed": self = .trustNeeded(try c.decode(TrustNeeded.self, forKey: .needed))
        case "ready": self = .ready(try c.decode(OpenedProject.self, forKey: .project))
        case let state: throw UnknownVariant(kind: "project open", value: state)
        }
    }
}

/// What the new-session flow knows about a chosen project, decided by the host under the trust the user gave.
public struct OpenedProject: Decodable, Sendable, Hashable {
    public let path: String
    public let name: String
    public let workflows: WorkflowsState
    public let tracker: TrackerAvailability
    /// Where Continue goes, as the host decides it.
    public let next: NewSessionNext
}

/// Where the new-session flow goes after the project: the tracker step, or an empty prompt in a checkout.
public enum NewSessionNext: Sendable, Hashable, Decodable {
    case tracker
    case prompt(CheckoutChoice)

    private enum Keys: String, CodingKey { case step, checkout }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .step) {
        case "tracker": self = .tracker
        case "prompt":
            switch try c.decode(String.self, forKey: .checkout) {
            case "source": self = .prompt(.source)
            case "new_worker": self = .prompt(.newWorker)
            case let checkout: throw UnknownVariant(kind: "next checkout", value: checkout)
            }
        case let step: throw UnknownVariant(kind: "next step", value: step)
        }
    }
}

public enum WorkflowsState: String, Decodable, Sendable {
    case off
    case notSetUp = "not_set_up"
    case ready
}

public enum TrackerAvailability: String, Decodable, Sendable {
    case none
    case available
}

public struct Projects: Decodable, Sendable, Hashable {
    public let favorites: [ProjectEntry]
    public let recent: [ProjectEntry]
}

/// A project's clone, for the new-session sheet.
public struct ProjectWorker: Decodable, Sendable, Hashable, Identifiable {
    public let name: String
    public let path: String
    public let label: String
    public let itemID: String?

    public var id: String { path }

    enum CodingKeys: String, CodingKey {
        case name, path, label
        case itemID = "item_id"
    }
}

/// One entry of a project's history.
public enum ProjectHistoryEntry: Sendable, Hashable, Identifiable, Decodable {
    /// When it last changed: the next page asks for older ones than the last page's oldest.
    public var updatedAt: UInt64 {
        switch self {
        case .session(_, _, _, let at), .archived(_, _, _, let at), .file(_, _, _, let at): at
        }
    }

    /// A stopped session, resumed by key.
    case session(key: SessionKey, title: String?, checkout: Checkout, updatedAt: UInt64)
    /// A session whose worker was deleted: kept, not resumable.
    case archived(key: SessionKey, title: String?, worker: String, updatedAt: UInt64)
    /// A pi session file no record has, resumed by its file.
    case file(file: String, title: String?, checkout: Checkout, updatedAt: UInt64)

    public var id: String {
        switch self {
        case .session(let key, _, _, _), .archived(let key, _, _, _): "session:\(key)"
        case .file(let file, _, _, _): "file:\(file)"
        }
    }

    public var title: String? {
        switch self {
        case .session(_, let title, _, _), .archived(_, let title, _, _), .file(_, let title, _, _): title
        }
    }

    private enum Keys: String, CodingKey {
        case kind, key, file, title, checkout, worker
        case updatedAt = "updated_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let title = try c.decodeIfPresent(String.self, forKey: .title)
        let updatedAt = try c.decode(UInt64.self, forKey: .updatedAt)
        switch try c.decode(String.self, forKey: .kind) {
        case "session":
            self = .session(
                key: try c.decode(SessionKey.self, forKey: .key), title: title,
                checkout: try c.decode(Checkout.self, forKey: .checkout), updatedAt: updatedAt)
        case "archived":
            self = .archived(
                key: try c.decode(SessionKey.self, forKey: .key), title: title,
                worker: try c.decode(String.self, forKey: .worker), updatedAt: updatedAt)
        case "file":
            self = .file(
                file: try c.decode(String.self, forKey: .file), title: title,
                checkout: try c.decode(Checkout.self, forKey: .checkout), updatedAt: updatedAt)
        case let kind: throw UnknownVariant(kind: "history entry", value: kind)
        }
    }
}

/// What deleting a worker does, for the confirmation: every session in it with what happens to it, and the work the
/// worker would lose. `seen` goes back with the deletion.
public struct WorkerDeleteCheck: Decodable, Sendable, Hashable {
    public struct Worker: Decodable, Sendable, Hashable {
        public let name: String
        public let path: String
        public let label: String?
    }

    public struct Session: Decodable, Sendable, Hashable, Identifiable {
        public let key: SessionKey
        public let title: String?
        public let fate: Fate
        public var id: SessionKey { key }
    }

    /// What the deletion does to a session (unless all its sessions are deleted).
    public enum Fate: String, Decodable, Sendable {
        /// Its pi runs: it stops, then is archived.
        case stops
        /// Kept in the project's History.
        case archived
        /// No conversation yet: removed.
        case removed
    }

    public let worker: Worker
    public let sessions: [Session]
    /// Uncommitted changes and unpushed commits.
    public let leftovers: [String]
    public let seen: JSON
}

/// A worker deletion's outcome: done, or refused with a reason to show (`changed`: check again).
public enum WorkerDeleteOutcome: Sendable, Hashable {
    case deleted(warning: String?)
    /// The worker changed since the check: show the confirmation again.
    case changed
    case refused(String)
}

/// A page of a project's stopped sessions, newest first.
public struct ProjectHistory: Decodable, Sendable, Hashable {
    public let sessions: [ProjectHistoryEntry]
    public let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case sessions
        case hasMore = "has_more"
    }
}

/// Where a new session runs.
public enum CheckoutChoice: Sendable, Hashable, Codable {
    case source
    case newWorker
    /// An existing worker, by name.
    case worker(String)

    private enum Keys: String, CodingKey { case kind, name }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "source": self = .source
        case "new_worker": self = .newWorker
        case "worker": self = .worker(try c.decode(String.self, forKey: .name))
        case let kind: throw UnknownVariant(kind: "new session checkout", value: kind)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .source: try c.encode("source", forKey: .kind)
        case .newWorker: try c.encode("new_worker", forKey: .kind)
        case .worker(let name):
            try c.encode("worker", forKey: .kind)
            try c.encode(name, forKey: .name)
        }
    }
}

/// A session not created yet: its project and choices, as a new-session draft holds them.
public struct NewSession: Sendable, Hashable {
    public var project: String
    public var checkout: CheckoutChoice
    public var mode: LaunchMode
    public var item: SessionItem?
    /// The model and thinking level it launches with; unchosen ones are pi's defaults.
    public var choice: ModelChoice

    public init(
        project: String, checkout: CheckoutChoice = .newWorker, mode: LaunchMode = .sandbox, item: SessionItem? = nil,
        choice: ModelChoice = .defaults
    ) {
        self.project = project
        self.checkout = checkout
        self.mode = mode
        self.item = item
        self.choice = choice
    }

    public var target: DraftTarget { .newSession(self) }
}
