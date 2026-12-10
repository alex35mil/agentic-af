import Foundation
import PitonKit

/// A fixed long conversation, as the daemon sends it, for measuring what the conversation costs to show: the bench
/// (`piton-bench`) serves it to the app's views, and PitonKit's performance tests apply it to the models. Generated from a
/// fixed seed, so every run sees the same items.
///
/// Turns of a user message, two agent messages with three to eight tool calls each, then the agent's answer. Agent text
/// is the Markdown agents write: paragraphs with inline code, bold, and links, lists, and fenced code blocks. Tool calls
/// carry realistic arguments and multi-line output previews; some are truncated, a few failed. Some prompts end with
/// pi's image notes.
public struct LongConversation: Sendable {
    public static let session: SessionKey = 1
    public static let workspace = "/Users/bench/Projects/app"
    public static let model = "claude-opus"
    static let time: Int64 = 1_700_000_000_000

    /// The items the snapshot sends, every one finished, oldest first. Their ids follow `older`'s.
    public let items: [JSON]
    /// Older items, before `items`: what loading earlier history pages through (`conversation.history`). Ids run from 1.
    public let older: [JSON]

    /// The conversation with `count` items in its window (200 is the daemon's largest, `MAX_WINDOW`), and `older` items
    /// before them. The window's items are the same text for any `older`; only their ids move up.
    public init(count: Int = 200, older: Int = 0) {
        var random = SeededRandom(seed: 0x5EED_0577)
        self.items = Self.turns(count: count, from: older + 1, calls: "call", &random)
        var earlier = SeededRandom(seed: 0x01DE_0582)
        self.older = Self.turns(count: older, from: 1, calls: "older-call", &earlier)
    }

    /// `count` items in turns, ids from `first`.
    private static func turns(count: Int, from first: Int, calls prefix: String, _ random: inout SeededRandom)
        -> [JSON]
    {
        var items: [JSON] = []
        var call = 0
        let id = { first + items.count }
        while items.count < count {
            items.append(Self.user(id: id(), text: Words.prompt(&random)))
            for _ in 0..<2 {
                let message = id()
                let calls = (0..<random.next(in: 3...8)).map { _ -> ToolCall in
                    call += 1
                    return ToolCall.random(id: "\(prefix)-\(call)", &random)
                }
                items.append(
                    Self.assistant(
                        id: message, text: Words.markdown(&random, paragraphs: 1...3), calls: calls, streaming: false))
                for tool in calls {
                    items.append(tool.item(id: id(), message: message, status: .finished))
                }
            }
            items.append(
                Self.assistant(
                    id: id(), text: Words.markdown(&random, paragraphs: 3...7), calls: [], streaming: false))
        }
        return Array(items.prefix(count))
    }

    /// The next item id after the conversation's.
    public var nextID: Int { older.count + items.count + 1 }

    /// A busy session's items, ids from 1: `older` items of turns, then a prompt and one agent message running `calls`
    /// tool calls, every one finished. The conversation draws the run as one block, so a window of raw items opens on
    /// little but that block.
    public static func busy(older: Int = 300, calls: Int = 300) -> [JSON] {
        var random = SeededRandom(seed: 0xB05E_0624)
        var items = turns(count: older, from: 1, calls: "busy-older", &random)
        items.append(user(id: items.count + 1, text: Words.prompt(&random)))
        let message = items.count + 1
        let run = (0..<calls).map { ToolCall.random(id: "busy-\($0)", &random) }
        items.append(assistant(id: message, text: nil, calls: run, streaming: false))
        for call in run { items.append(call.item(id: items.count + 1, message: message, status: .finished)) }
        return items
    }

    // MARK: Lines

    /// The title the conversation's session has.
    public static let title = "Measure the conversation"
    /// The view every snapshot is of: one fixed view for the whole run.
    public static let view: ViewID = 1

    /// The `snapshot` line, with every item of the window.
    public func snapshot(seq: Int, status: SessionStatus) -> JSON {
        Self.snapshot(
            session: Self.session, seq: seq, items: items, hasMore: !older.isEmpty, title: Self.title, status: status)
    }

    /// A `snapshot` line of `session` with `items`; `hasMore` when older items can be loaded.
    public static func snapshot(
        session: SessionKey, seq: Int, items: [JSON], hasMore: Bool, title: String, status: SessionStatus
    ) -> JSON {
        .object([
            "type": .string("snapshot"), "session": .integer(Int64(session)), "view": .integer(Int64(view)),
            "seq": .integer(Int64(seq)), "items": .array(items), "has_more": .bool(hasMore),
            "state": state(status: status, title: title),
        ])
    }

    /// The reply to `conversation.history` with `items`, a slice of the session's items: more remain before it unless it
    /// starts at the first.
    public static func history(session: SessionKey, _ items: ArraySlice<JSON>) -> JSON {
        .object([
            "type": .string("conversation_history"), "session": .integer(Int64(session)),
            "items": .array(Array(items)), "has_more": .bool(items.startIndex > 0),
        ])
    }

    /// Where the items before item `before` end in `items`: the index of the first item at or after it.
    public static func end(of items: [JSON], before: Int) -> Int {
        items.firstIndex { item in
            switch item["id"] {
            case .integer(let id)?: id >= before
            case .null?, .bool?, .number?, .string?, .array?, .object?, nil: false
            }
        } ?? items.count
    }

    /// The `sessions` line: the one live session.
    public static func sessions(status: SessionStatus) -> JSON {
        sessions([entry(session: session, title: title, status: status)])
    }

    /// The `sessions` line with `entries` (`entry`), all in the same project.
    public static func sessions(_ entries: [JSON]) -> JSON {
        .object([
            "type": .string("sessions"), "drafts": .array([]), "groups": .array([]), "sessions": .array(entries),
        ])
    }

    /// A live session's entry in the `sessions` line, with `draft` in its prompt box when given.
    public static func entry(
        session: SessionKey, title: String, status: SessionStatus, draft: String? = nil
    ) -> JSON {
        var fields: [String: JSON] = [
            "key": .integer(Int64(session)), "project": .string(workspace),
            "checkout": .object(["kind": .string("source")]), "workspace": .string(workspace),
            "mode": .string("host"), "title": .string(title), "state": .string("live"),
            "status": .string(status.rawValue), "active_at": .integer(time), "clients": .integer(1),
            "updated_at": .integer(time), "message_at": .integer(time),
        ]
        if let draft {
            fields["draft"] = .object([
                "key": .string("bench-draft-\(session)"), "text": .string(draft), "images": .array([]),
                "updated_at": .integer(time),
            ])
        }
        return .object(fields)
    }

    /// A prompt box's text of a few lines, as a user mid-message has it: what `--draft` puts in the bench's box.
    public static let draft =
        "Let me check one more thing first:\n- the scroll position after a page lands\n- the box's height"

    /// The session view's state: a working session has a run, so the conversation shows its verb, and what it's doing
    /// (`doing`, the core's `RunActivity`: `{type: thinking}`, `{type: tool, name}`) when given.
    public static func state(status: SessionStatus, title: String = title, doing: JSON = .null) -> JSON {
        let run: JSON =
            switch status {
            case .working: .object(["verb": .string("Cooking spaghetti"), "doing": doing])
            case .idle, .needsInput, .stopping: .null
            }
        return
            .object([
                "status": .string(status.rawValue), "workspace": .string(workspace), "mode": .string("host"),
                "session_id": .string("bench"), "session_file": .null, "session_name": .null,
                "title": .string(title),
                "model": .object([
                    "provider": .string("anthropic"), "id": .string(model), "name": .string("Claude Opus"),
                    "thinking": .array(["off", "low", "medium", "high"].map(JSON.string)),
                ]),
                "thinking_level": .string("high"),
                "queue": .object(["messages": .array([])]),
                "dialogs": .array([]), "questions": .array([]), "run": run,
            ])
    }

    /// A `change` line.
    public static func change(seq: Int, _ change: JSON, session: SessionKey = session) -> JSON {
        .object([
            "type": .string("change"), "session": .integer(Int64(session)), "seq": .integer(Int64(seq)),
            "change": change,
        ])
    }

    // MARK: Items

    public static func user(id: Int, text: String) -> JSON {
        .object([
            "type": .string("user"), "id": .integer(Int64(id)), "timestamp": .integer(time + Int64(id)),
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
        ])
    }

    /// An agent message: its thinking (while it thinks), its text, and its tool calls.
    public static func assistant(
        id: Int, thinking: String? = nil, text: String?, calls: [ToolCall], streaming: Bool
    ) -> JSON {
        var content: [JSON] = []
        if let thinking {
            content.append(.object(["type": .string("thinking"), "thinking": .string(thinking)]))
        }
        if let text { content.append(.object(["type": .string("text"), "text": .string(text)])) }
        content += calls.map {
            .object([
                "type": .string("toolCall"), "id": .string($0.id), "name": .string($0.name), "arguments": $0.args,
            ])
        }
        let stop: JSON = streaming ? .null : .string(calls.isEmpty ? "stop" : "toolUse")
        return .object([
            "type": .string("assistant"), "id": .integer(Int64(id)), "timestamp": .integer(time + Int64(id)),
            "content": .array(content), "streaming": .bool(streaming), "stop_reason": stop, "error": .null,
            "model": .string(model),
        ])
    }

    /// One tool call, and what it returned.
    public struct ToolCall: Sendable {
        public let id: String
        public let name: String
        public let args: JSON
        public let output: String
        public let failed: Bool
        public let truncated: Bool

        /// Where a tool item is in its run.
        public enum Status: Sendable {
            case pending
            case running(preview: String?)
            /// Done, or failed for a call that fails.
            case finished
        }

        /// Its tool item.
        public func item(id: Int, message: Int, status: Status) -> JSON {
            let (name, preview): (String, String?) =
                switch status {
                case .pending: ("pending", nil)
                case .running(let preview): ("running", preview)
                case .finished: (failed ? "error" : "done", output)
                }
            var fields: [String: JSON] = [
                "type": .string("tool"), "id": .integer(Int64(id)), "call_id": .string(self.id),
                "message": .integer(Int64(message)), "name": .string(self.name), "kind": kind(finished: status),
                "status": .string(name), "preview": preview.map(JSON.string) ?? .null, "truncated": .bool(truncated),
                "actions": .array([action]),
            ]
            // When it ran, as the core says: a running call ticks from its start; a finished one took a few seconds.
            switch status {
            case .pending: break
            case .running:
                fields["started_at"] = .integer(Int64(Date().timeIntervalSince1970 * 1000))
            case .finished:
                fields["started_at"] = .integer(time - 4_000)
                fields["duration_ms"] = .integer(3_200)
            }
            return .object(fields)
        }

        /// What it does, as the core says it (`ToolAction::all`).
        private var action: JSON {
            switch name {
            case "bash": .object(["type": .string("ran")])
            case "read": .object(["type": .string("read")])
            case "edit":
                .object([
                    "type": .string("edited"),
                    "file": .string(URL(fileURLWithPath: args["path"]?.string ?? "").lastPathComponent),
                ])
            default: .object(["type": .string("used"), "tool": .string(name)])
            }
        }

        /// Its kind, as the core works it out (`cli/src/session/tool_call.rs`): a finished read counts its lines.
        private func kind(finished status: Status) -> JSON {
            let text = { (key: String) in args[key]?.string ?? "" }
            switch name {
            case "bash": return .object(["type": .string("bash"), "command": .string(text("command"))])
            case "read":
                var kind: [String: JSON] = ["type": .string("read"), "path": .string(text("path"))]
                if case .finished = status, !failed {
                    kind["lines"] = .integer(
                        Int64(output.split(separator: "\n", omittingEmptySubsequences: false).count))
                }
                return .object(kind)
            case "edit": return .object(["type": .string("edit"), "path": .string(text("path"))])
            default: return .object(["type": .string("other"), "input": .string(text("pattern"))])
            }
        }

        /// A `bash` call printing `lines` lines, as the streaming phase runs it.
        public static func bash(id: String, lines: Int) -> ToolCall {
            var random = SeededRandom(seed: 0xBA5B)
            return ToolCall(
                id: id, name: "bash", args: .object(["command": .string("mise run apps:test:unit 2>&1 | tail -40")]),
                output: Words.output(&random, lines: lines), failed: false, truncated: false)
        }

        static func random(id: String, _ random: inout SeededRandom) -> ToolCall {
            let path = Words.path(&random)
            let lines = random.next(in: 4...40)
            switch random.next(in: 0...9) {
            case 0...3:
                return ToolCall(
                    id: id, name: "bash", args: .object(["command": .string(Words.command(&random))]),
                    output: Words.output(&random, lines: lines), failed: random.next(in: 0...12) == 0,
                    truncated: lines > 30)
            case 4...6:
                return ToolCall(
                    id: id, name: "read", args: .object(["path": .string(path)]),
                    output: Words.code(&random, lines: lines), failed: false, truncated: lines > 30)
            case 7...8:
                return ToolCall(
                    id: id, name: "edit",
                    args: .object([
                        "path": .string(path), "oldText": .string(Words.code(&random, lines: 3)),
                        "newText": .string(Words.code(&random, lines: 4)),
                    ]), output: "Successfully replaced 1 block(s) in \(path).", failed: false, truncated: false)
            default:
                return ToolCall(
                    id: id, name: "rg",
                    args: .object(["pattern": .string(Words.word(&random)), "path": .string("apps/packages")]),
                    output: Words.matches(&random, lines: lines), failed: false, truncated: false)
            }
        }
    }
}

/// Text from a fixed vocabulary, in the shapes agents and tools produce.
public enum Words {
    static let vocabulary = [
        "the", "history", "view", "renders", "each", "item", "when", "model", "changes", "session", "daemon", "client",
        "scroll", "position", "layout", "measure", "cost", "frame", "update", "message", "tool", "call", "output",
        "preview", "markdown", "parse", "stream", "delta", "snapshot", "window", "column", "panel", "spinner", "state",
        "apply", "change", "store", "connection", "actor", "thread", "main", "busy", "time", "sample", "regex", "line",
        "note", "image", "strip", "text", "block", "code", "list", "link", "inline", "bold", "theme", "token", "color",
    ]

    static func word(_ random: inout SeededRandom) -> String {
        vocabulary[random.next(in: 0...(vocabulary.count - 1))]
    }

    static func sentence(_ random: inout SeededRandom) -> String {
        var parts: [String] = []
        for index in 0..<random.next(in: 8...22) {
            var word = word(&random)
            switch random.next(in: 0...20) {
            case 0: word = "`\(word)()`"
            case 1: word = "**\(word)**"
            case 2: word = "[\(word)](https://example.com/\(word))"
            default: if index == 0 { word = word.capitalized }
            }
            parts.append(word)
        }
        return parts.joined(separator: " ") + "."
    }

    static func paragraph(_ random: inout SeededRandom) -> String {
        (0..<random.next(in: 2...5)).map { _ in sentence(&random) }.joined(separator: " ")
    }

    /// Agent Markdown: paragraphs, with a list or a fenced code block after some of them.
    static func markdown(_ random: inout SeededRandom, paragraphs: ClosedRange<Int>) -> String {
        var blocks: [String] = []
        for _ in 0..<random.next(in: paragraphs) {
            blocks.append(paragraph(&random))
            switch random.next(in: 0...3) {
            case 0:
                blocks.append(
                    (0..<random.next(in: 2...6)).map { _ in "- " + sentence(&random) }.joined(separator: "\n"))
            case 1:
                blocks.append("```swift\n" + code(&random, lines: random.next(in: 4...20)) + "\n```")
            default: break
            }
        }
        return blocks.joined(separator: "\n\n")
    }

    /// Streamed agent text: `count` chunks of a few characters each, as a model's deltas arrive.
    public static func deltas(_ count: Int) -> [String] {
        var random = SeededRandom(seed: 0xDE17A)
        let text = markdown(&random, paragraphs: 12...12)
        var chunks: [String] = []
        var rest = Substring(text)
        while chunks.count < count {
            if rest.isEmpty { rest = Substring("\n\n" + text) }
            let size = min(rest.count, random.next(in: 8...24))
            chunks.append(String(rest.prefix(size)))
            rest = rest.dropFirst(size)
        }
        return chunks
    }

    /// A prompt; one in four ends with pi's notes about images it resized or converted.
    static func prompt(_ random: inout SeededRandom) -> String {
        var text = paragraph(&random)
        if random.next(in: 0...3) == 0 {
            text +=
                "\n[Image: original 3604x2440, displayed at 2000x1354. Multiply coordinates by 1.80 to map to original image.]"
                + "\n[Image converted from image/heic to image/png.]"
        }
        return text
    }

    static func path(_ random: inout SeededRandom) -> String {
        let package = ["PitonKit", "PitonUI"][random.next(in: 0...1)]
        return "apps/packages/\(package)/Sources/\(word(&random).capitalized)/"
            + "\(word(&random).capitalized)\(word(&random).capitalized).swift"
    }

    static func command(_ random: inout SeededRandom) -> String {
        switch random.next(in: 0...3) {
        case 0: "rg -n \"\(word(&random))\" apps/packages | head -40"
        case 1: "mise run apps:test:unit 2>&1 | tail -20"
        case 2: "git diff --stat main...HEAD"
        default: "ls -la \(path(&random))"
        }
    }

    static func code(_ random: inout SeededRandom, lines: Int) -> String {
        (0..<lines).map { index in
            let indent = String(repeating: "    ", count: random.next(in: 0...2))
            switch index % 4 {
            case 0:
                return "\(indent)let \(word(&random)) = \(word(&random)).\(word(&random))(\(random.next(in: 0...99)))"
            case 1: return "\(indent)// \(sentence(&random))"
            case 2: return "\(indent)guard let \(word(&random)) else { return nil }"
            default: return "\(indent)\(word(&random)).\(word(&random)) = \"\(word(&random))\""
            }
        }.joined(separator: "\n")
    }

    static func output(_ random: inout SeededRandom, lines: Int) -> String {
        (0..<lines).map { _ in
            let words = (0..<random.next(in: 3...9)).map { _ in word(&random) }.joined(separator: " ")
            return "\(path(&random)):\(random.next(in: 1...400)): \(words)"
        }.joined(separator: "\n")
    }

    static func matches(_ random: inout SeededRandom, lines: Int) -> String {
        (0..<lines).map { _ in "\(path(&random)):\(random.next(in: 1...400)):    \(sentence(&random))" }
            .joined(separator: "\n")
    }
}

/// SplitMix64: the same numbers for the same seed, on every machine.
struct SeededRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func next(in range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.count))
    }
}
