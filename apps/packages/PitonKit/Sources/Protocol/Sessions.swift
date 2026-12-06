import Foundation

// The session list's wire types: sessions, drafts, checkouts, and a session's state and steps.
// Mirrored from the daemon: see `Protocol.swift`.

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
    /// Unix milliseconds of its conversation's newest message: when it last moved. Nil until it has one.
    public let messageAt: UInt64?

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
        case messageAt = "message_at"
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
        messageAt = try c.decodeIfPresent(UInt64.self, forKey: .messageAt)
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
    /// Unix milliseconds of the status's last change, or the launch: its last activity.
    public let activeAt: UInt64
    public let clients: Int
    public let pid: UInt32?
    /// pi's current session id and file; they change on `switch_session` / `new_session`.
    public let piID: String?
    public let piFile: String?

    enum CodingKeys: String, CodingKey {
        case status, clients, pid
        case activeAt = "active_at"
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
