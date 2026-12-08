import Foundation

// A session view's state: its queue, dialogs, the questions the daemon asks, and their answers.
// Mirrored from the daemon: see `Protocol.swift`.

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

/// A run in progress: the verb the core picked for it ("Cooking spaghetti"), the same on every device.
public struct ActiveRun: Codable, Sendable, Hashable {
    public let verb: String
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
