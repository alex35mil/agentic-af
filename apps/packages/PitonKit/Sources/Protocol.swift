import Foundation

#if canImport(UIKit)
    import UIKit
#endif

// The `view` protocol, mirrored from the daemon (cli/src/apps/protocol.rs, cli/src/session/view.rs; spec in docs/design.md,
// "Session view" and "The `view` protocol"). Kept in sync by fixtures the daemon's tests write
// (Tests/Fixtures) and PitonKitTests decode.

public typealias SessionKey = UInt64
public typealias ItemID = UInt64

// MARK: Session list

public enum LaunchMode: String, Codable, Sendable {
    case sandbox
    case host
}

public enum SessionStatus: String, Codable, Sendable {
    case idle
    case working
    case needsInput = "needs_input"
    case stopping
}

/// One entry of the session list: a Piton session in any state but archived. See "Sessions" in docs/design.md.
public struct SessionEntry: Decodable, Sendable, Hashable, Identifiable {
    /// Piton's session key: the session's identity from its draft on, kept across restarts.
    public let key: SessionKey
    /// The project: its source checkout.
    public let project: String
    public let checkout: Checkout
    /// The folder pi runs in; nil until a new worker is created.
    public let workspace: String?
    public let mode: LaunchMode
    public let title: String?
    /// The tracker item the session was created for.
    public let item: SessionItem?
    public let state: SessionState
    /// Its prompt box's draft: a live session's composer, or a failed first run's kept prompt.
    public let draft: SessionDraft?
    /// The model and thinking level a first run launches with, until it launched; a live session's are its view's.
    public let choice: ModelChoice
    /// Unix milliseconds of its last change.
    public let updatedAt: UInt64

    public var id: SessionKey { key }

    /// The live pi's state, while it runs.
    public var live: LiveSession? {
        switch state {
        case .live(let live): live
        case .creating, .failed, .stopped: nil
        }
    }

    private enum Keys: String, CodingKey {
        case key, project, checkout, workspace, mode, title, item, draft, choice
        case updatedAt = "updated_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        choice = try c.decodeIfPresent(ModelChoice.self, forKey: .choice) ?? .defaults
        key = try c.decode(SessionKey.self, forKey: .key)
        project = try c.decode(String.self, forKey: .project)
        checkout = try c.decode(Checkout.self, forKey: .checkout)
        workspace = try c.decodeIfPresent(String.self, forKey: .workspace)
        mode = try c.decode(LaunchMode.self, forKey: .mode)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        item = try c.decodeIfPresent(SessionItem.self, forKey: .item)
        draft = try c.decodeIfPresent(SessionDraft.self, forKey: .draft)
        updatedAt = try c.decode(UInt64.self, forKey: .updatedAt)
        state = try SessionState(from: decoder)
    }
}

/// A session's prompt box text, as the list carries it: its key (saves go under it), its text, and when it was typed.
public struct SessionDraft: Decodable, Sendable, Hashable {
    public let key: String
    public let text: String
    public let images: [DraftImage]
    public let updatedAt: UInt64

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        text = try c.decode(String.self, forKey: .text)
        images = try c.decodeIfPresent([DraftImage].self, forKey: .images) ?? []
        updatedAt = try c.decode(UInt64.self, forKey: .updatedAt)
    }

    enum CodingKeys: String, CodingKey {
        case key, text, images
        case updatedAt = "updated_at"
    }
}

/// The unsent text and images of a prompt box, kept by the daemon so every client shows them. One model for every
/// prompt box: a session not created yet, a live session's, a failed first run's kept prompt. It exists only while it
/// has text or images. See "Drafts" in docs/design.md.
public struct Draft: Decodable, Sendable, Hashable, Identifiable {
    /// The client's id for it (a UUID made when its prompt box opened).
    public let key: String
    public let text: String
    /// The images attached, in order: their data comes by id (`draft.image`).
    public let images: [DraftImage]
    public let target: DraftTarget
    /// Unix milliseconds of when its text was typed: the newer save wins.
    public let updatedAt: UInt64

    public var id: String { key }

    enum CodingKeys: String, CodingKey {
        case key, text, target, images
        case updatedAt = "updated_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        text = try c.decode(String.self, forKey: .text)
        images = try c.decodeIfPresent([DraftImage].self, forKey: .images) ?? []
        target = try c.decode(DraftTarget.self, forKey: .target)
        updatedAt = try c.decode(UInt64.self, forKey: .updatedAt)
    }
}

/// One image of a draft, as the host lists it: its id (its data comes by id), type, and size in bytes.
public struct DraftImage: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let mimeType: String
    public let size: Int

    public init(id: String, mimeType: String, size: Int) {
        self.id = id
        self.mimeType = mimeType
        self.size = size
    }

    enum CodingKeys: String, CodingKey {
        case id, size
        case mimeType = "mime_type"
    }
}

/// The image types the agent takes. Anything else is converted to PNG before it's attached.
public enum AttachableImage {
    public static let types = ["image/png", "image/jpeg", "image/gif", "image/webp"]
    /// The host's limits: per image, and per draft.
    public static let maxBytes = 20 * 1024 * 1024
    public static let maxPerDraft = 10
}

/// What a draft is for.
public enum DraftTarget: Sendable, Hashable, Codable {
    /// A session that doesn't exist yet: its project (the source checkout) and choices.
    case newSession(NewSession)
    /// An existing session's prompt box.
    case session(SessionKey)

    private enum Keys: String, CodingKey { case kind, project, checkout, mode, item, choice, session }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "new_session":
            self = .newSession(
                NewSession(
                    project: try c.decode(String.self, forKey: .project),
                    checkout: try c.decode(CheckoutChoice.self, forKey: .checkout),
                    mode: try c.decode(LaunchMode.self, forKey: .mode),
                    item: try c.decodeIfPresent(SessionItem.self, forKey: .item),
                    choice: try c.decodeIfPresent(ModelChoice.self, forKey: .choice) ?? .defaults))
        case "session": self = .session(try c.decode(SessionKey.self, forKey: .session))
        case let kind: throw UnknownVariant(kind: "draft target", value: kind)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .newSession(let session):
            try c.encode("new_session", forKey: .kind)
            try c.encode(session.project, forKey: .project)
            try c.encode(session.checkout, forKey: .checkout)
            try c.encode(session.mode, forKey: .mode)
            try c.encodeIfPresent(session.item, forKey: .item)
            if !session.choice.isEmpty { try c.encode(session.choice, forKey: .choice) }
        case .session(let key):
            try c.encode("session", forKey: .kind)
            try c.encode(key, forKey: .session)
        }
    }

    var json: JSON {
        // Encoding a plain value can't fail.
        (try? JSONDecoder().decode(JSON.self, from: JSONEncoder().encode(self))) ?? .null
    }
}

/// Where in its project a session runs. The daemon decides it from the worker's git config and folder layout
/// (`<repo>.workers/<name>` next to `<repo>`), so clients never parse folder names.
public enum Checkout: Sendable, Hashable, Decodable {
    /// The project's source checkout.
    case source
    /// A new worker the session creates when it's submitted.
    case newWorker
    /// A worker of the project, `<repo>.workers/<name>`.
    case worker(name: String)

    private enum Keys: String, CodingKey { case kind, name }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "source": self = .source
        case "new_worker": self = .newWorker
        case "worker": self = .worker(name: try c.decode(String.self, forKey: .name))
        case let kind: throw UnknownVariant(kind: "checkout", value: kind)
        }
    }
}

/// The tracker item a session was created for.
public struct SessionItem: Codable, Sendable, Hashable {
    public let id: String
    /// `#12` or `ENG-12`; nil for a Linear Project.
    public let reference: String?
    public let title: String

    public init(id: String, reference: String?, title: String) {
        self.id = id
        self.reference = reference
        self.title = title
    }
}

/// A session's state, with what each state's view needs. A session exists from its submit on; until then its prompt is
/// a `Draft`.
public enum SessionState: Sendable, Hashable, Decodable {
    /// Running its steps.
    case creating(run: SessionRun, step: SessionStep)
    case live(LiveSession)
    /// A step failed or timed out. A first run's prompt is its `draft`, to edit before a retry.
    case failed(run: SessionRun, step: SessionStep, error: StepError, message: String)
    /// Its pi ended: it resumes (`session.resume`) any time.
    case stopped

    private enum Keys: String, CodingKey { case state, run, step, error, message }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .state) {
        case "creating":
            self = .creating(
                run: try c.decode(SessionRun.self, forKey: .run), step: try c.decode(SessionStep.self, forKey: .step))
        case "live": self = .live(try LiveSession(from: decoder))
        case "failed":
            self = .failed(
                run: try c.decode(SessionRun.self, forKey: .run), step: try c.decode(SessionStep.self, forKey: .step),
                error: try c.decode(StepError.self, forKey: .error),
                message: try c.decode(String.self, forKey: .message))
        case "stopped": self = .stopped
        case let state: throw UnknownVariant(kind: "session state", value: state)
        }
    }
}

/// A live session's pi.
public struct LiveSession: Decodable, Sendable, Hashable {
    public let status: SessionStatus
    public let clients: Int
    public let pid: UInt32?
    /// pi's current session id and file; they change on `switch_session` / `new_session`.
    public let piID: String?
    public let piFile: String?

    enum CodingKeys: String, CodingKey {
        case status, clients, pid
        case piID = "pi_id"
        case piFile = "pi_file"
    }
}

/// Which run of the steps: the first, which ends by sending the draft, or a resume.
public enum SessionRun: String, Decodable, Sendable {
    case first
    case resume
}

/// A creation step, in the order a first run takes them.
public enum SessionStep: String, Decodable, Sendable, CaseIterable {
    case title
    case worker
    case launch
    case prompt

    /// What the step is doing, as the creation screen and the session list say it. Starting the agent and sending it
    /// the first prompt read as one.
    public var status: String {
        switch self {
        case .title: "Generating title\u{2026}"
        case .worker: "Preparing the worker\u{2026}"
        case .launch, .prompt: "Starting the agent\u{2026}"
        }
    }
}

/// Why a step failed, with what a retry needs to answer.
public enum StepError: Sendable, Hashable, Decodable {
    case title
    /// The new worker was refused; a protected-files refusal carries what the user approves before a retry.
    case worker(protectedFiles: ProtectedFilesUpdate?)
    /// The repository needs the user's trust first: decide, then retry.
    case trustNeeded(TrustNeeded)
    case launch
    case prompt
    case timedOut
    case interrupted
    case fileInUse(session: SessionKey)

    private enum Keys: String, CodingKey { case kind, refusal, needed, session }
    private enum RefusalKeys: String, CodingKey { case kind }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "title": self = .title
        case "worker":
            let refusal = try c.nestedContainer(keyedBy: RefusalKeys.self, forKey: .refusal)
            switch try refusal.decode(String.self, forKey: .kind) {
            case "protected_files_update":
                self = .worker(protectedFiles: try c.decode(ProtectedFilesUpdate.self, forKey: .refusal))
            default: self = .worker(protectedFiles: nil)
            }
        case "trust_needed": self = .trustNeeded(try c.decode(TrustNeeded.self, forKey: .needed))
        case "launch": self = .launch
        case "prompt": self = .prompt
        case "timed_out": self = .timedOut
        case "interrupted": self = .interrupted
        case "file_in_use": self = .fileInUse(session: try c.decode(SessionKey.self, forKey: .session))
        case let kind: throw UnknownVariant(kind: "step error", value: kind)
        }
    }
}

/// A new worker's checkout would change protected files: the user approves `target`'s changes, then the session retries.
public struct ProtectedFilesUpdate: Decodable, Sendable, Hashable {
    public let upstream: String
    /// The commit the approval names.
    public let target: String
    /// The files it changes, relative to the worker.
    public let files: [String]
}

// MARK: Projects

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
public enum HistorySession: Sendable, Hashable, Identifiable, Decodable {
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
    public let sessions: [HistorySession]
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

// MARK: Items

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

// MARK: State

public struct Queue: Codable, Sendable, Hashable {
    public let steering: [String]
    public let followUp: [String]

    enum CodingKeys: String, CodingKey {
        case steering
        case followUp = "follow_up"
    }
}

public struct ViewState: Codable, Sendable, Hashable {
    public let status: SessionStatus
    public let workspace: String
    public let mode: LaunchMode
    public let sessionID: String?
    public let sessionFile: String?
    public let sessionName: String?
    public let title: String?
    /// The model pi answers with, with the levels it supports; none before pi has one.
    public let model: ModelOption?
    public let thinkingLevel: ThinkingLevel?
    public let queue: Queue
    /// Pending extension dialogs: pi's `extension_ui_request` records.
    public let dialogs: [Dialog]
    /// Pending Piton questions, typed: answered with `session.decide`.
    public let questions: [Question]

    enum CodingKeys: String, CodingKey {
        case status, workspace, mode, title, model, queue, dialogs, questions
        case sessionID = "session_id"
        case sessionFile = "session_file"
        case sessionName = "session_name"
        case thinkingLevel = "thinking_level"
    }
}

/// A pending dialog, from pi's `extension_ui_request`.
public struct Dialog: Codable, Sendable, Hashable, Identifiable {
    public enum Method: String, Codable, Sendable {
        case select, confirm, input, editor
    }

    public let id: String
    public let method: Method
    public let title: String?
    public let message: String?
    public let options: [String]?
    public let placeholder: String?
    public let prefill: String?
    public let timeout: Int?
}

/// A question Piton asks, typed. Today one kind: the block question for a command.
public struct Question: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case command
    }

    /// Who brought the question.
    public enum Asker: String, Codable, Sendable {
        /// The agent asked to run its command again.
        case agent
        /// The command failed on a block, and Piton asks to run it again.
        case piton
        /// Code in pi's process (an extension, a workflow tool) asks to run a program outside the session's sandbox.
        case pi
    }

    public let id: String
    public let kind: Kind
    public let asker: Asker
    public let command: String
    public let reason: String?
    /// What the sandbox refused when the command last ran (`operation path`).
    public let refusals: [String]
    /// What the command opens, for `open`.
    public let note: String?
    /// Where the daemon's own rendering shows it; the app keeps its own switch, starting here.
    public let runtime: CommandRuntime
    public let wording: Wording
    /// The command and its subcommand plus ` *`.
    public let suggestedPattern: String
    /// The session's environment variables set by files the agent could write: what a host run gets that the agent
    /// may have chosen.
    public let writableVars: [WritableVars]

    public struct Wording: Codable, Sendable, Hashable {
        public let sandbox: String
        public let host: String

        public func text(_ runtime: CommandRuntime) -> String {
            switch runtime {
            case .sandbox: sandbox
            case .host: host
            }
        }
    }

    public struct WritableVars: Codable, Sendable, Hashable {
        /// The file that set them; nil when the tool named none.
        public let source: String?
        public let names: [String]
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, asker, command, reason, refusals, note, runtime, wording
        case suggestedPattern = "suggested_pattern"
        case writableVars = "writable_vars"
    }
}

/// Where an approved command runs again.
public enum CommandRuntime: String, Codable, Sendable, Hashable, CaseIterable {
    /// The session's sandbox with everything lifted except protected files, configuration, and the daemon's state.
    case sandbox
    /// The host, with no sandbox.
    case host
}

/// Where an "always" answer saves its entry.
public enum PersistScope: String, Codable, Sendable, Hashable, CaseIterable {
    case project
    case global
}

/// A typed answer to a Piton question (`session.decide`).
public enum Decision: Sendable, Hashable {
    case once(CommandRuntime)
    /// Run this exact command there without asking until the session ends; nothing saved.
    case session(CommandRuntime)
    case deny
    /// Run it and save a `[[sandbox.commands]]` entry for `pattern`.
    case always(CommandRuntime, scope: PersistScope, pattern: String)

    var json: JSON {
        switch self {
        case .once(let runtime): .object(["once": .string(runtime.rawValue)])
        case .session(let runtime): .object(["session": .string(runtime.rawValue)])
        case .deny: .string("deny")
        case .always(let runtime, let scope, let pattern):
            .object([
                "always": .object([
                    "runtime": .string(runtime.rawValue), "scope": .string(scope.rawValue),
                    "pattern": .string(pattern),
                ])
            ])
        }
    }
}

/// How to answer a dialog (pi's `extension_ui_response` fields).
public enum DialogAnswer: Sendable, Hashable {
    case value(String)
    case confirmed(Bool)
    case cancelled

    var json: JSON {
        switch self {
        case .value(let v): .object(["value": .string(v)])
        case .confirmed(let c): .object(["confirmed": .bool(c)])
        case .cancelled: .object(["cancelled": .bool(true)])
        }
    }
}

// MARK: Changes

public enum DeltaField: String, Codable, Sendable {
    case text
    case thinking
}

public enum Change: Sendable, Hashable {
    case append(Item)
    case replace(Item)
    /// Append `text` to `content[index][field]` of assistant item `item`.
    case delta(item: ItemID, index: Int, field: DeltaField, text: String)
    case state(ViewState)
    /// The conversation was replaced; a new snapshot follows.
    case reset
}

extension Change: Codable {
    private enum Keys: String, CodingKey { case op, item, index, field, text, state }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let op = try c.decode(String.self, forKey: .op)
        switch op {
        case "append": self = .append(try c.decode(Item.self, forKey: .item))
        case "replace": self = .replace(try c.decode(Item.self, forKey: .item))
        case "delta":
            self = .delta(
                item: try c.decode(ItemID.self, forKey: .item),
                index: try c.decode(Int.self, forKey: .index),
                field: try c.decode(DeltaField.self, forKey: .field),
                text: try c.decode(String.self, forKey: .text))
        case "state": self = .state(try c.decode(ViewState.self, forKey: .state))
        case "reset": self = .reset
        default: throw UnknownVariant(kind: "change", value: op)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .append(let item):
            try c.encode("append", forKey: .op)
            try c.encode(item, forKey: .item)
        case .replace(let item):
            try c.encode("replace", forKey: .op)
            try c.encode(item, forKey: .item)
        case .delta(let item, let index, let field, let text):
            try c.encode("delta", forKey: .op)
            try c.encode(item, forKey: .item)
            try c.encode(index, forKey: .index)
            try c.encode(field, forKey: .field)
            try c.encode(text, forKey: .text)
        case .state(let state):
            try c.encode("state", forKey: .op)
            try c.encode(state, forKey: .state)
        case .reset:
            try c.encode("reset", forKey: .op)
        }
    }
}

// MARK: Incoming lines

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

/// Daemon-wide state.
public struct DaemonState: Codable, Sendable, Hashable {
    /// `<package version> (<git commit>[-dirty])` of the running daemon.
    public let version: String
    /// This host's identity: stable across restarts and kept when the host's state moves to a replacement Mac.
    public let hostID: String
    /// Keep-awake is enabled: the Mac is held awake while sessions are live (idle ones too), so the phone can reach
    /// them. `keep_awake` in the host's `config.host.toml`, toggled from the apps.
    public let keepAwake: Bool
    /// The Mac is being held awake right now (enabled and at least one live session).
    public let awake: Bool
    public let sessions: Int
    /// Host logging: this Mac's app, the daemon, and the phone-log collector.
    public let logging: HostLogging
    /// Every setting the apps show: its value, where it lives, and whether it waits for a restart.
    public let settings: [Setting]
    /// The client file's `[[keyboard.shortcuts]]` blocks as written, every device's (the last good read's when the
    /// file can't be used).
    public let keyboardShortcuts: [KeymapBlockWire]
    /// The theme this device draws with, and every theme for the pickers.
    public let theme: ThemeState
    /// Why the host's configuration files can't be used right now (the settings are the last good values).
    public let settingsError: String?
    /// The credential refresh: none, waiting for its sessions, restarting them, or how the last one ended.
    public let credentialRefresh: CredentialRefresh

    enum CodingKeys: String, CodingKey {
        case version, awake, sessions, logging, settings, theme
        case hostID = "host_id"
        case keepAwake = "keep_awake"
        case keyboardShortcuts = "keyboard_shortcuts"
        case settingsError = "settings_error"
        case credentialRefresh = "credential_refresh"
    }

    public func setting(_ scope: SettingScope, _ key: String) -> Setting? {
        settings.first { $0.scope == scope && $0.key == key }
    }
}

/// Which of the host's global files a setting lives in.
public enum SettingScope: String, Codable, Sendable, Hashable {
    /// `config.host.toml` / `config.host.local.toml`: how the daemon runs and this host's preferences.
    case host
    /// `config.client.toml`: the apps' preferences, each for every device or per device section. It has no local file.
    case client
    /// The global `config.toml` / `config.local.toml`: the defaults every project inherits.
    case project

    /// The file of `placement`, as the user sees it.
    public func fileName(_ placement: SettingPlacement) -> String {
        switch (self, placement) {
        case (.host, .shared): "config.host.toml"
        case (.host, .local): "config.host.local.toml"
        case (.client, .shared), (.client, .local): "config.client.toml"
        case (.project, .shared): "config.toml"
        case (.project, .local): "config.local.toml"
        }
    }
}

/// The device a client runs on, as its hello tells the host: it decides which of the client file's device sections
/// apply.
public enum ClientDevice: String, Codable, Sendable, Hashable, CaseIterable {
    case mac
    case iphone
    case ipad

    /// The device this app runs on: the Mac app is `mac`; the iOS app tells an iPad from an iPhone by its idiom.
    @MainActor public static var current: ClientDevice {
        #if os(macOS)
            .mac
        #else
            switch UIDevice.current.userInterfaceIdiom {
            case .pad: .ipad
            // The iOS app runs on iPhone and iPad only; any other idiom it might report is a phone-sized one.
            case .phone, .mac, .tv, .carPlay, .vision, .unspecified: .iphone
            @unknown default: .iphone
            }
        #endif
    }

    /// The sections that apply to this device, broadest first.
    public var sections: [DeviceSection] {
        switch self {
        case .mac: [.default, .mac]
        case .iphone: [.default, .mobile, .iphone]
        case .ipad: [.default, .mobile, .ipad]
        }
    }
}

/// One section of a client setting's value: every device, or the devices it names. Named by device, never by OS.
public enum DeviceSection: String, Codable, Sendable, Hashable, CaseIterable {
    /// Every device.
    case `default`
    case mac
    /// iPhone and iPad.
    case mobile
    case iphone
    case ipad
}

/// Where a setting's value is set.
public enum SettingLocation: Codable, Sendable, Hashable {
    /// A host or project setting: the file of its pair that sets it; nil when neither does (the default applies).
    case file(placement: SettingPlacement?)
    /// A client setting: every section the client file sets, and the one in effect on this device (nil: none applies,
    /// the default does).
    case devices(sections: [DeviceSection: JSON], section: DeviceSection?)

    enum CodingKeys: String, CodingKey { case kind, placement, sections, section }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "file": self = .file(placement: try c.decodeIfPresent(SettingPlacement.self, forKey: .placement))
        case "devices":
            let raw = try c.decode([String: JSON].self, forKey: .sections)
            var sections: [DeviceSection: JSON] = [:]
            for (name, value) in raw {
                guard let section = DeviceSection(rawValue: name) else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .sections, in: c, debugDescription: "unknown device section \(name)")
                }
                sections[section] = value
            }
            self = .devices(sections: sections, section: try c.decodeIfPresent(DeviceSection.self, forKey: .section))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown setting location \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .file(let placement):
            try c.encode("file", forKey: .kind)
            try c.encode(placement, forKey: .placement)
        case .devices(let sections, let section):
            try c.encode("devices", forKey: .kind)
            try c.encode(
                Dictionary(uniqueKeysWithValues: sections.map { ($0.key.rawValue, $0.value) }), forKey: .sections)
            try c.encode(section, forKey: .section)
        }
    }
}

/// A settings change the host refused: the key and the host's reason.
public struct SettingsProblem: Sendable, Hashable {
    public let key: String
    public let message: String
}

/// Where a settings change goes: a file of a host or project setting's pair, or a client setting's device section.
public enum SettingTarget: Sendable, Hashable {
    /// `local`: move it to the `.local` file (`true`) or the shared one (`false`); nil keeps it where it is.
    case file(local: Bool?)
    /// Set (or, with `null`, remove) this section; the host also removes this device's narrower sections, so the chosen
    /// one is in effect here.
    case section(DeviceSection)
}

/// One setting of the host: a key of one of its global files.
public struct Setting: Codable, Sendable, Hashable, Identifiable {
    /// The key as written in its file (`stop.kill_after` is `[stop] kill_after`).
    public let key: String
    public let scope: SettingScope
    /// The value in effect: the file's (for a client setting, on this device), else the default.
    public let value: JSON
    /// Where the value is set.
    public let location: SettingLocation
    public let valueType: SettingValueType
    public let applies: SettingApplies
    /// Whether the apps may change it.
    public let editable: Bool
    /// Something the user should fix, shown with the setting: an integration enabled but not installed.
    public let warning: String?

    public var id: String { "\(scope.rawValue).\(key)" }

    enum CodingKeys: String, CodingKey {
        case key, scope, value, location, applies, editable, warning
        case valueType = "value_type"
    }

    /// The file of its pair a host or project setting is in; nil for a client setting, or when no file sets it.
    public var placement: SettingPlacement? {
        switch location {
        case .file(let placement): placement
        case .devices: nil
        }
    }
}

/// Which file of a scope's pair sets a key: the shared one (every host through dotfiles) or the `.local` one (this
/// host).
public enum SettingPlacement: String, Codable, Sendable {
    case shared
    case local
}

public enum SettingValueType: Codable, Sendable, Hashable {
    case bool
    case text
    case textList
    case integer
    /// A length of time as text (`"10s"`); `"never"` too when `never`.
    case duration(never: Bool)
    case choice(options: [String])
    /// Several of the listed options.
    case choiceList(options: [String])
    /// A table of keys (paths, hosts, names) to one of the listed values: one row per entry.
    case map(values: [String])

    enum CodingKeys: String, CodingKey { case kind, options, values, never }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "bool": self = .bool
        case "text": self = .text
        case "text_list": self = .textList
        case "integer": self = .integer
        case "duration": self = .duration(never: try c.decode(Bool.self, forKey: .never))
        case "choice": self = .choice(options: try c.decode([String].self, forKey: .options))
        case "choice_list": self = .choiceList(options: try c.decode([String].self, forKey: .options))
        case "map": self = .map(values: try c.decode([String].self, forKey: .values))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown setting value type \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .bool: try c.encode("bool", forKey: .kind)
        case .text: try c.encode("text", forKey: .kind)
        case .textList: try c.encode("text_list", forKey: .kind)
        case .integer: try c.encode("integer", forKey: .kind)
        case .duration(let never):
            try c.encode("duration", forKey: .kind)
            try c.encode(never, forKey: .never)
        case .choice(let options):
            try c.encode("choice", forKey: .kind)
            try c.encode(options, forKey: .options)
        case .choiceList(let options):
            try c.encode("choice_list", forKey: .kind)
            try c.encode(options, forKey: .options)
        case .map(let values):
            try c.encode("map", forKey: .kind)
            try c.encode(values, forKey: .values)
        }
    }
}

/// When a change takes effect.
public enum SettingApplies: Codable, Sendable, Hashable {
    /// At once, or for the next session.
    case live
    /// When the daemon restarts; `pending` when it changed since the daemon started.
    case restart(pending: Bool)

    enum CodingKeys: String, CodingKey { case kind, pending }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "live": self = .live
        case "restart": self = .restart(pending: try c.decode(Bool.self, forKey: .pending))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown setting applies \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .live: try c.encode("live", forKey: .kind)
        case .restart(let pending):
            try c.encode("restart", forKey: .kind)
            try c.encode(pending, forKey: .pending)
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
        default: throw UnknownVariant(kind: "line", value: type)
        }
    }
}

// MARK: Requests

// MARK: Workspaces

/// A node of the daemon's roots' tree: a folder holding projects somewhere below it, or a project.
public enum WorkspaceNode: Sendable, Hashable, Identifiable, Decodable {
    /// A folder with the projects below it (never empty).
    case group(name: String, path: String, children: [WorkspaceNode])
    /// A project to start sessions in (workers aren't listed).
    case workspace(name: String, path: String)

    public var id: String { path }

    public var path: String {
        switch self {
        case .group(_, let path, _), .workspace(_, let path): path
        }
    }

    public var name: String {
        switch self {
        case .group(let name, _, _), .workspace(let name, _): name
        }
    }

    private enum Keys: String, CodingKey { case kind, name, path, children }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        let name = try c.decode(String.self, forKey: .name)
        let path = try c.decode(String.self, forKey: .path)
        switch kind {
        case "group":
            self = .group(name: name, path: path, children: try c.decode([WorkspaceNode].self, forKey: .children))
        case "workspace": self = .workspace(name: name, path: path)
        default: throw UnknownVariant(kind: "workspace node", value: kind)
        }
    }
}

/// Every project under the daemon's roots, in their folders. `truncated`: the walk stopped early (a root as wide as the
/// home folder); what it found by then is listed.
public struct WorkspaceTree: Sendable, Hashable, Decodable {
    public let roots: [WorkspaceNode]
    public let truncated: Bool

    public init(roots: [WorkspaceNode], truncated: Bool) {
        self.roots = roots
        self.truncated = truncated
    }
}

// MARK: Tracker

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

public enum SendMode: String, Sendable {
    /// A prompt when idle; a follow-up while the agent works.
    case prompt
    case steer
    case followUp = "follow_up"
}

/// What a repository's trust lets in: the question the apps ask before its first session.
public struct TrustNeeded: Sendable, Hashable, Decodable {
    /// The source checkout the decision is kept for (workers share it).
    public let source: String
    /// Every granting entry of its committed `config.toml`, one line each.
    public let grants: [String]
    /// The grants the user hasn't trusted yet (all of them when never asked).
    public let added: [String]
    public let resources: Resources

    public struct Resources: Sendable, Hashable, Decodable {
        /// pi's project files present in the checkout (`.pi/extensions`, …).
        public let pi: [String]
        /// The servers of the repository's `.piton/mcp.json`.
        public let mcpServers: [String]

        private enum Keys: String, CodingKey {
            case pi
            case mcpServers = "mcp_servers"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            pi = try c.decode([String].self, forKey: .pi)
            mcpServers = try c.decode([String].self, forKey: .mcpServers)
        }

        public init(pi: [String], mcpServers: [String]) {
            self.pi = pi
            self.mcpServers = mcpServers
        }
    }

    /// Whether `grant` is one the user hasn't trusted, while others were (worth marking as new).
    public func isNew(_ grant: String) -> Bool {
        added.count < grants.count && added.contains(grant)
    }

    public init(source: String, grants: [String], added: [String], resources: Resources) {
        self.source = source
        self.grants = grants
        self.added = added
        self.resources = resources
    }
}

/// The user's answer to the trust question.
public enum TrustDecision: String, Sendable {
    case trusted
    case declined
}

/// What creating a session came to: a session (a draft, or running its steps when submitted at once), or the
/// repository's trust question first.
public enum CreateOutcome: Sendable, Hashable {
    case created(SessionEntry)
    case trustNeeded(TrustNeeded)

    /// The created session; throws when the repository needed trust (for callers that create only where nothing is
    /// left to decide, such as tests in a scratch checkout).
    public func session() throws -> SessionEntry {
        switch self {
        case .created(let entry): entry
        case .trustNeeded(let needed): throw Connection.RequestError.refused("\(needed.source) needs your trust first")
        }
    }

    /// The created session's key; nil when the repository needed trust.
    public var created: SessionKey? {
        switch self {
        case .created(let entry): entry.key
        case .trustNeeded: nil
        }
    }
}

/// A request on a `view` connection (without its id).
public enum Request: Sendable, Hashable {
    case sessionsList
    case sessionsSubscribe
    case daemonState
    /// Changes one setting of `scope`; `value: .null` returns it to the default (for a client setting, removes the
    /// section). `target` is a file for host and project settings, a device section for client ones.
    case settingsSet(scope: SettingScope, key: String, value: JSON, target: SettingTarget)
    /// Changes bindings in the client file's block for `context` and `device` (the last with exactly those and no
    /// `override`, or a new one; with `newBlock`, always a new one at the end).
    case keyboardEdit(context: [KeymapContext], device: BlockDevice?, newBlock: Bool, changes: [KeymapChange])
    /// Switches host logging until the policy expires or the daemon restarts.
    case daemonLogging(LoggingPolicy)
    /// Every project under the daemon's roots, in their folders.
    case workspacesTree
    /// One list of the workspace's tracker's open items that no worker is for yet, for a creation route tab.
    case trackerIssues(workspace: String, list: TrackerList)
    /// The open items of the workspace's tracker that `query` finds: the item a reference names, or a text search.
    case trackerSearch(workspace: String, query: String)
    /// Favorites and recent projects.
    case projectsList
    /// Adds a project to the host's favorites, or removes it: replies with the projects as they are now.
    case projectFavorite(project: String, favorite: Bool)
    /// A project's workers.
    case projectWorkers(project: String)
    /// A page of a project's stopped sessions.
    case projectSessions(project: String, before: UInt64?, limit: Int?)
    /// A project chosen for a new session: its trust question first, else what the flow does next.
    case projectOpen(project: String)
    /// Saves a prompt box's text under its draft id: creates, saves, or (empty) deletes the draft. `at` is when it was
    /// typed (Unix ms).
    case draftSave(key: String, target: DraftTarget, text: String, at: UInt64)
    /// Changes what a new session's draft is for.
    case draftRetarget(key: String, target: DraftTarget)
    /// Adds an image to a draft, creating the draft for `target` when needed.
    case draftAttach(key: String, target: DraftTarget, mimeType: String, data: Data, at: UInt64)
    /// Removes one image from a draft.
    case draftDetach(key: String, image: String)
    /// One image of a draft, with its data.
    case draftImage(key: String, image: String)
    /// Creates a session from a saved new-session draft.
    case sessionCreate(draft: String)
    /// Runs a failed session's steps again; `approve` answers a new worker's protected-files question.
    case sessionRetry(SessionKey, approve: String?)
    /// Resumes a stopped session.
    case sessionResume(SessionKey)
    /// Resumes a project's pi session file that no record has.
    case sessionResumeFile(project: String, file: String)
    /// Discards a draft or a failed first run; cancels a failed resume.
    case sessionDiscard(SessionKey)
    case sessionRename(SessionKey, title: String)
    /// The models a session can use, and what it starts with.
    case modelsList(ModelsFor)
    /// A failed first run's model and thinking level: its retry launches with them.
    case sessionChoose(SessionKey, ModelChoice)
    /// The model a live session's pi answers with from its next turn.
    case sessionSetModel(SessionKey, ModelRef)
    /// The thinking level a live session's pi uses from its next turn.
    case sessionSetThinking(SessionKey, ThinkingLevel)
    /// Deletes a session for good: its record and pi's file.
    case sessionDelete(SessionKey)
    /// Deletes a project's pi session file that no record has.
    case sessionDeleteFile(project: String, file: String)
    /// What deleting a worker would do.
    case workerDeleteCheck(path: String)
    /// Deletes a worker the user confirmed, with the check's `seen`.
    case workerDelete(path: String, seen: JSON, deleteSessions: Bool)
    /// The user's answer to a create that came back `trustNeeded`, for the grants they were shown.
    case trustDecide(workspace: String, decision: TrustDecision, grants: [String])
    case sessionStop(SessionKey)
    case sessionWatch(SessionKey, from: UInt64?, limit: Int?)
    case sessionUnwatch(SessionKey)
    case sessionHistory(SessionKey, before: ItemID, limit: Int?)
    case sessionToolOutput(SessionKey, callID: String)
    /// One image's data, by the id in its reference block.
    case sessionImage(SessionKey, image: ImageID)
    /// `messageID` is this client's id for the message: the daemon passes a message to pi once however often it's sent
    /// with the same id, so a send whose reply was lost can be repeated safely.
    /// A message; `draft` is the prompt box's draft, whose images go with it.
    case sessionSend(SessionKey, messageID: String, text: String, mode: SendMode, draft: String?)
    case sessionAbort(SessionKey)
    case sessionAnswer(SessionKey, requestID: String, answer: DialogAnswer)
    case sessionDecide(SessionKey, question: String, decision: Decision)
    /// The secrets the live sessions' fnox proxies use.
    case credentialsList
    /// Clears `secrets` from fnox's daemon and restarts the sessions that use them; `wait` once the user agreed to wait
    /// for busy ones.
    case credentialsRefresh(CredentialSecrets, wait: Bool)
    /// Cancels the refresh that waits.
    case credentialsCancel

    /// The request as a JSON object with `id`.
    public func json(id: String) -> JSON {
        var fields: [String: JSON] = ["id": .string(id)]
        func session(_ key: SessionKey) { fields["session"] = .integer(Int64(key)) }
        switch self {
        case .sessionsList:
            fields["type"] = .string("sessions.list")
        case .daemonState:
            fields["type"] = .string("daemon.state")
        case .settingsSet(let scope, let key, let value, let target):
            fields["type"] = .string("settings.set")
            fields["scope"] = .string(scope.rawValue)
            fields["key"] = .string(key)
            fields["value"] = value
            switch target {
            case .file(let local): if let local { fields["local"] = .bool(local) }
            case .section(let section): fields["section"] = .string(section.rawValue)
            }
        case .keyboardEdit(let context, let device, let newBlock, let changes):
            fields["type"] = .string("keyboard.edit")
            fields["context"] = .array(context.map { .string($0.rawValue) })
            if let device { fields["device"] = .string(device.rawValue) }
            if newBlock { fields["new_block"] = .bool(true) }
            fields["changes"] = .array(
                changes.map { change in
                    let binding: JSON =
                        switch change.binding {
                        case .some(.action(let action)): .string(action.rawValue)
                        case .some(.off): .bool(false)
                        case nil: .null
                        }
                    return .object(["sequence": .string(change.sequence.description), "binding": binding])
                })
        case .daemonLogging(let policy):
            fields["type"] = .string("daemon.logging")
            // Encoding a plain Codable enum can't fail.
            fields["policy"] = try! JSONDecoder().decode(JSON.self, from: JSONEncoder().encode(policy))
        case .sessionsSubscribe:
            fields["type"] = .string("sessions.subscribe")
        case .workspacesTree:
            fields["type"] = .string("workspaces.tree")
        case .trackerIssues(let workspace, let list):
            fields["type"] = .string("tracker.issues")
            fields["workspace"] = .string(workspace)
            fields["list"] = .string(list.rawValue)
        case .trackerSearch(let workspace, let query):
            fields["type"] = .string("tracker.search")
            fields["workspace"] = .string(workspace)
            fields["query"] = .string(query)
        case .projectsList:
            fields["type"] = .string("projects.list")
        case .projectFavorite(let project, let favorite):
            fields["type"] = .string("project.favorite")
            fields["project"] = .string(project)
            fields["favorite"] = .bool(favorite)
        case .projectWorkers(let project):
            fields["type"] = .string("project.workers")
            fields["project"] = .string(project)
        case .projectSessions(let project, let before, let limit):
            fields["type"] = .string("project.sessions")
            fields["project"] = .string(project)
            if let before { fields["before"] = .integer(Int64(before)) }
            if let limit { fields["limit"] = .integer(Int64(limit)) }
        case .projectOpen(let project):
            fields["type"] = .string("project.open")
            fields["project"] = .string(project)
        case .draftSave(let key, let target, let text, let at):
            fields["type"] = .string("draft.save")
            fields["draft"] = .string(key)
            fields["target"] = target.json
            fields["text"] = .string(text)
            fields["at"] = .integer(Int64(at))
        case .draftAttach(let key, let target, let mimeType, let data, let at):
            fields["type"] = .string("draft.attach")
            fields["draft"] = .string(key)
            fields["target"] = target.json
            fields["mime_type"] = .string(mimeType)
            fields["data"] = .string(data.base64EncodedString())
            fields["at"] = .integer(Int64(at))
        case .draftDetach(let key, let image):
            fields["type"] = .string("draft.detach")
            fields["draft"] = .string(key)
            fields["image"] = .string(image)
        case .draftImage(let key, let image):
            fields["type"] = .string("draft.image")
            fields["draft"] = .string(key)
            fields["image"] = .string(image)
        case .draftRetarget(let key, let target):
            fields["type"] = .string("draft.retarget")
            fields["draft"] = .string(key)
            fields["target"] = target.json
        case .sessionCreate(let draft):
            fields["type"] = .string("session.create")
            fields["draft"] = .string(draft)
        case .sessionRetry(let key, let approve):
            fields["type"] = .string("session.retry")
            session(key)
            if let approve { fields["approve"] = .string(approve) }
        case .sessionResume(let key):
            fields["type"] = .string("session.resume")
            session(key)
        case .sessionResumeFile(let project, let file):
            fields["type"] = .string("session.resume")
            fields["project"] = .string(project)
            fields["file"] = .string(file)
        case .sessionDiscard(let key):
            fields["type"] = .string("session.discard")
            session(key)
        case .sessionRename(let key, let title):
            fields["type"] = .string("session.rename")
            session(key)
            fields["title"] = .string(title)
        case .modelsList(let target):
            fields["type"] = .string("models.list")
            switch target {
            case .session(let key): session(key)
            case .target(let target): fields["target"] = target.json
            }
        case .sessionChoose(let key, let choice):
            fields["type"] = .string("session.choose")
            session(key)
            if case .object(let chosen) = choice.json {
                for (name, value) in chosen { fields[name] = value }
            }
        case .sessionSetModel(let key, let model):
            fields["type"] = .string("session.set_model")
            session(key)
            fields["model"] = .object(["provider": .string(model.provider), "id": .string(model.id)])
        case .sessionSetThinking(let key, let level):
            fields["type"] = .string("session.set_thinking")
            session(key)
            fields["level"] = .string(level.rawValue)
        case .sessionDelete(let key):
            fields["type"] = .string("session.delete")
            session(key)
        case .sessionDeleteFile(let project, let file):
            fields["type"] = .string("session.delete")
            fields["project"] = .string(project)
            fields["file"] = .string(file)
        case .workerDeleteCheck(let path):
            fields["type"] = .string("worker.delete_check")
            fields["path"] = .string(path)
        case .workerDelete(let path, let seen, let deleteSessions):
            fields["type"] = .string("worker.delete")
            fields["path"] = .string(path)
            fields["seen"] = seen
            fields["delete_sessions"] = .bool(deleteSessions)
        case .trustDecide(let workspace, let decision, let grants):
            fields["type"] = .string("trust.decide")
            fields["workspace"] = .string(workspace)
            fields["decision"] = .string(decision.rawValue)
            fields["grants"] = .array(grants.map { .string($0) })
        case .sessionStop(let key):
            fields["type"] = .string("session.stop")
            session(key)
        case .sessionWatch(let key, let from, let limit):
            fields["type"] = .string("session.watch")
            session(key)
            if let from { fields["from"] = .integer(Int64(from)) }
            if let limit { fields["limit"] = .integer(Int64(limit)) }
        case .sessionUnwatch(let key):
            fields["type"] = .string("session.unwatch")
            session(key)
        case .sessionHistory(let key, let before, let limit):
            fields["type"] = .string("session.history")
            session(key)
            fields["before"] = .integer(Int64(before))
            if let limit { fields["limit"] = .integer(Int64(limit)) }
        case .sessionToolOutput(let key, let callID):
            fields["type"] = .string("session.tool_output")
            session(key)
            fields["call_id"] = .string(callID)
        case .sessionImage(let key, let image):
            fields["type"] = .string("session.image")
            session(key)
            fields["image"] = .integer(Int64(image))
        case .sessionSend(let key, let messageID, let text, let mode, let draft):
            fields["type"] = .string("session.send")
            session(key)
            fields["message_id"] = .string(messageID)
            fields["text"] = .string(text)
            fields["mode"] = .string(mode.rawValue)
            if let draft { fields["draft"] = .string(draft) }
        case .sessionAbort(let key):
            fields["type"] = .string("session.abort")
            session(key)
        case .sessionAnswer(let key, let requestID, let answer):
            fields["type"] = .string("session.answer")
            session(key)
            fields["request_id"] = .string(requestID)
            fields["answer"] = answer.json
        case .sessionDecide(let key, let question, let decision):
            fields["type"] = .string("session.decide")
            session(key)
            fields["question"] = .string(question)
            fields["answer"] = decision.json
        case .credentialsList:
            fields["type"] = .string("credentials.list")
        case .credentialsRefresh(let secrets, let wait):
            fields["type"] = .string("credentials.refresh")
            fields["secrets"] = secrets.json
            fields["wait"] = .bool(wait)
        case .credentialsCancel:
            fields["type"] = .string("credentials.cancel")
        }
        return .object(fields)
    }
}

/// The hello that opens a `view` connection from a client on `device`.
public func viewHello(client: String, device: ClientDevice) -> JSON {
    .object([
        "protocol": .string("view"), "version": .integer(Int64(protocolVersion)), "client": .string(client),
        "device": .string(device.rawValue),
    ])
}
