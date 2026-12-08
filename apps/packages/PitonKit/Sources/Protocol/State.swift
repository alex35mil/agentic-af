import Foundation

// A session view's state: its queue, dialogs, the questions the daemon asks, and their answers.
// Mirrored from the daemon: see `Protocol.swift`.

/// The messages waiting for the agent: the daemon holds them until pi's boundaries, so each can be edited, removed, or
/// switched until it's delivered.
public struct Queue: Codable, Sendable, Hashable {
    public let messages: [QueuedMessage]

    public init(messages: [QueuedMessage] = []) {
        self.messages = messages
    }
}

/// The daemon's id for a queued message.
public typealias QueuedMessageID = UInt64

public struct QueuedMessage: Codable, Sendable, Hashable, Identifiable {
    public let id: QueuedMessageID
    /// How it's delivered: a steer at the next turn boundary, a follow-up when the run would stop.
    public let lane: Delivery
    public let text: String
    public let images: [QueuedImage]
    public let state: QueuedState
    /// Whether Send Now applies (the core decides: the agent is idle, and it's waiting or kept after an abort).
    public let sendable: Bool

    public init(
        id: QueuedMessageID, lane: Delivery, text: String, images: [QueuedImage] = [], state: QueuedState,
        sendable: Bool = false
    ) {
        self.id = id
        self.lane = lane
        self.text = text
        self.images = images
        self.state = state
        self.sendable = sendable
    }

    /// Whether the user can change it: waiting or kept after an abort.
    public var changeable: Bool {
        switch state {
        case .waiting, .paused: true
        case .editing, .sending: false
        }
    }
}

/// An image of a queued message, fetched as a conversation's are (`session.image`).
public struct QueuedImage: Codable, Sendable, Hashable {
    public let image: ImageID
    public let mimeType: String

    enum CodingKeys: String, CodingKey {
        case image
        case mimeType = "mime_type"
    }
}

/// A change to a queued message.
public enum QueueChange: Sendable, Hashable {
    case remove(QueuedMessageID)
    /// Moves it to the other lane (steer or follow-up), at that lane's end.
    case switchLane(QueuedMessageID)
    /// Sends it now: first at the next boundary while the agent works, a run of its own when idle.
    case sendNow(QueuedMessageID)
    /// Opens it in the prompt box whose draft is `draft`: the box shows it, and gets back what it had when the edit ends.
    case edit(QueuedMessageID, draft: String)
    /// Leaves the edit: the message stays as it was.
    case cancelEdit(draft: String)
}

/// What a sent message became.
public enum SentMessage: Sendable, Equatable {
    /// pi has it (a prompt, a steer, or a follow-up the queue holds).
    case delivered
    /// The prompt box held a queued message: it was saved as edited, and the box gets back what it had (nil: empty).
    case edited(box: Draft?)
}

/// What a queue change did.
public enum QueueOutcome: Sendable, Equatable {
    case done
    /// The prompt box's draft now (the queued message, or what the box had before): nil when the box is empty.
    case box(Draft?)
    /// The daemon couldn't: the message was sent or removed, is with the agent, or is being edited.
    case refused(QueueRefusal, message: String)
}

/// Why the daemon refused a queue change.
public enum QueueRefusal: String, Sendable, Equatable {
    case alreadySent = "already_sent"
    case sending
    case beingEdited = "being_edited"
    case otherEditing = "other_editing"
    case notEditing = "not_editing"
    case agentWorking = "agent_working"
    /// A code this app doesn't know.
    case other
}

/// Where a queued message is.
public enum QueuedState: String, Codable, Sendable, Hashable {
    /// Waiting for its boundary.
    case waiting
    /// Kept after an abort until the user sends it.
    case paused
    /// Open in the prompt box.
    case editing
    /// Given to the agent: it's being delivered.
    case sending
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
    /// The run pi is working on, from its start until it settles.
    public let run: ActiveRun?
    /// The compaction pi is running, from its start until it ends.
    public let compaction: ActiveCompaction?

    enum CodingKeys: String, CodingKey {
        case status, workspace, mode, title, model, queue, dialogs, questions, run, compaction
        case sessionID = "session_id"
        case sessionFile = "session_file"
        case sessionName = "session_name"
        case thinkingLevel = "thinking_level"
    }
}

/// A run in progress: the verb the core picked for it ("Cooking spaghetti"), the same on every device, and what it's
/// doing now, when the core can tell.
public struct ActiveRun: Codable, Sendable, Hashable {
    public let verb: String
    public let doing: RunActivity?
}

/// What a run is doing now.
public enum RunActivity: Sendable, Hashable {
    case thinking
    case writing
    /// A tool call, by the tool's name.
    case tool(String)
}

extension RunActivity: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, name
    }

    private enum Kind: String, Codable {
        case thinking, writing, tool
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .thinking: self = .thinking
        case .writing: self = .writing
        case .tool: self = .tool(try container.decode(String.self, forKey: .name))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .thinking: try container.encode(Kind.thinking, forKey: .type)
        case .writing: try container.encode(Kind.writing, forKey: .type)
        case .tool(let name):
            try container.encode(Kind.tool, forKey: .type)
            try container.encode(name, forKey: .name)
        }
    }
}

/// A compaction in progress, and why pi started it.
public struct ActiveCompaction: Codable, Sendable, Hashable {
    public let reason: CompactionReason
}

/// Why pi compacts.
public enum CompactionReason: String, Codable, Sendable, Hashable {
    /// The user asked (`compact`).
    case manual
    /// The context passed pi's threshold.
    case threshold
    /// The model refused the context as too long.
    case overflow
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
    /// Set when the core recognized the dialog as a file review: it's shown as one, with its diff from
    /// `session.file_review`.
    public let review: FileReview?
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
