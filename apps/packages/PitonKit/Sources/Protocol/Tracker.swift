import Foundation

// A project's tracker items, as the creation route lists them.
// Mirrored from the daemon: see `Protocol.swift`.

/// Which tracker list the creation route shows: each is a tab, asked for when it opens.
public enum TrackerList: String, Sendable, Hashable {
    /// By Priority, then the tracker's manual order.
    case priority
    /// Newest first.
    case recent
}

/// What a workspace's tracker returned for a list (`tracker.issues`) or a search (`tracker.search`). Items a worker of
/// the project is already for are left out.
public enum TrackerListing: Sendable, Hashable, Decodable {
    /// The workspace doesn't use workflows: no tracker step. `path` is the file that turned them off.
    case workflowsOff(path: String)
    /// Workflows are on, but there's no tracker to read.
    case noTracker(TrackerOff)
    /// The items, in the list's or the search's order: the tracker's, then the forge's incoming pull requests.
    /// `provider` is the tracker's (nil with only a forge); `problems` are roles that failed while the other read.
    case ready(provider: TrackerProvider?, items: [TrackerItem], problems: [String])

    private enum Keys: String, CodingKey { case state, path, provider, items, problems }
    private struct Problem: Decodable { let message: String }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let state = try c.decode(String.self, forKey: .state)
        switch state {
        case "workflows_off": self = .workflowsOff(path: try c.decode(String.self, forKey: .path))
        case "no_tracker": self = .noTracker(try TrackerOff(from: decoder))
        case "ready":
            self = .ready(
                provider: try c.decodeIfPresent(TrackerProvider.self, forKey: .provider),
                items: try c.decode([TrackerItem].self, forKey: .items),
                problems: (try c.decodeIfPresent([Problem].self, forKey: .problems) ?? []).map(\.message))
        default: throw UnknownVariant(kind: "tracker listing", value: state)
        }
    }
}

/// Why a workspace with workflows on has no tracker.
public enum TrackerOff: Sendable, Hashable, Decodable {
    /// No `[tracker]` in its configuration chain.
    case absent
    /// `provider = "none"` in the nearest `[tracker]`, at `path`.
    case disabled(path: String)

    private enum Keys: String, CodingKey { case reason, path }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let reason = try c.decode(String.self, forKey: .reason)
        switch reason {
        case "absent": self = .absent
        case "disabled": self = .disabled(path: try c.decode(String.self, forKey: .path))
        default: throw UnknownVariant(kind: "tracker off reason", value: reason)
        }
    }
}

public enum TrackerProvider: String, Sendable, Hashable, Decodable {
    case github
    case linear
}

/// One open item: a GitHub issue, or a Linear issue or Project.
public struct TrackerItem: Sendable, Hashable, Identifiable, Decodable {
    /// Stable identity (`github:<owner>/<repo>#<n>`, `linear:issue:<uuid>`, `linear:project:<uuid>`).
    public let id: String
    /// `#12` or `ENG-12`; nil for a Linear Project.
    public let reference: String?
    public let title: String
    public let url: String
    public let kind: TrackerItemKind
    public let status: TrackerStatus
    /// The Priority's name; nil when unset.
    public let priority: String?
    /// ISO 8601, as the tracker reports it.
    public let createdAt: String
    /// The first prompt that starts work on it (`/task #12 Title `), as the daemon builds it.
    public let prompt: String
    /// The project's worker for it, when it has one: only a lookup by reference or link finds such an item.
    public let worker: String?
    /// Its page on the GitHub Project board, when it's on the board (read with it: no request to show it).
    public let boardURL: String?

    private enum Keys: String, CodingKey {
        case id, reference, title, url, kind, status, priority, prompt, worker
        case createdAt = "created_at"
        case boardURL = "board_url"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        reference = try c.decodeIfPresent(String.self, forKey: .reference)
        title = try c.decode(String.self, forKey: .title)
        url = try c.decode(String.self, forKey: .url)
        kind = try c.decode(TrackerItemKind.self, forKey: .kind)
        status = try c.decode(TrackerStatus.self, forKey: .status)
        priority = try c.decodeIfPresent(String.self, forKey: .priority)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        prompt = try c.decode(String.self, forKey: .prompt)
        worker = try c.decodeIfPresent(String.self, forKey: .worker)
        boardURL = try c.decodeIfPresent(String.self, forKey: .boardURL)
    }

    /// What a session made for it keeps: its id, reference, and title.
    public var sessionItem: SessionItem { SessionItem(id: id, reference: reference, title: title) }
}

/// What starting an item makes.
public enum TrackerItemKind: Sendable, Hashable, Decodable {
    case epic
    case task(parent: TrackerParent)
    /// An incoming pull request of the forge: reviewing it.
    case pullRequest
    /// Top-level work on a tracker with no Epic Kind label to tell an Epic from a standalone Task: the agent decides.
    case unclassified

    private enum Keys: String, CodingKey { case kind, parent }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "epic": self = .epic
        case "task": self = .task(parent: try c.decode(TrackerParent.self, forKey: .parent))
        case "pull_request": self = .pullRequest
        case "unclassified": self = .unclassified
        default: throw UnknownVariant(kind: "tracker item kind", value: kind)
        }
    }
}

public enum TrackerParent: Sendable, Hashable, Decodable {
    /// An Epic's Task; `reference` is nil for a Linear Project.
    case epic(reference: String?, title: String)
    /// A standalone Task.
    case none

    private enum Keys: String, CodingKey { case kind, reference, title }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "epic":
            self = .epic(
                reference: try c.decodeIfPresent(String.self, forKey: .reference),
                title: try c.decode(String.self, forKey: .title))
        case "none": self = .none
        default: throw UnknownVariant(kind: "tracker parent", value: kind)
        }
    }
}

/// An item's Status.
public enum TrackerStatus: Sendable, Hashable, Decodable {
    /// The tracker's own name, and the open lifecycle it maps to in the configuration (nil when the configuration
    /// doesn't name it).
    case set(name: String, lifecycle: TrackerLifecycle?)
    /// A GitHub Project item with no Status.
    case unset

    private enum Keys: String, CodingKey { case state, name, lifecycle }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let state = try c.decode(String.self, forKey: .state)
        switch state {
        case "set":
            self = .set(
                name: try c.decode(String.self, forKey: .name),
                lifecycle: try c.decodeIfPresent(TrackerLifecycle.self, forKey: .lifecycle))
        case "unset": self = .unset
        default: throw UnknownVariant(kind: "tracker status", value: state)
        }
    }
}

/// The lifecycle values an open item can have: adopting queued work differs from resuming started work.
public enum TrackerLifecycle: String, Sendable, Hashable, Decodable {
    case backlog
    case todo
    case inProgress = "in_progress"
    case inReview = "in_review"
}
