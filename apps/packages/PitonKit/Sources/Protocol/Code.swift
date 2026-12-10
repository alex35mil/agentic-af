import Foundation

// Highlighted code and file diffs: `code.highlight`, `session.file_review`, and `session.tool_diff` replies.
// Mirrored from the daemon: see `Protocol.swift` (`cli/src/code/`, `cli/src/session/file_change.rs`).

/// What a run of code is: one fixed set across every language. Themes color each (`color.syntax.<meaning>`).
public enum CodeMeaning: String, Codable, Sendable, Hashable, CaseIterable {
    case keyword, type, module, function, variable, property, constant, number, string, escape, comment, `operator`,
        punctuation, tag, attribute, label, heading, link
}

/// A run of one line's text with one meaning; nil is plain text.
public struct CodeRun: Codable, Sendable, Hashable {
    public let text: String
    public let meaning: CodeMeaning?

    public init(text: String, meaning: CodeMeaning? = nil) {
        self.text = text
        self.meaning = meaning
    }
}

/// Code as lines of runs; each line stands alone (a comment spanning lines is a run on each).
public struct HighlightedCode: Codable, Sendable, Hashable {
    /// The language the core highlighted it as; nil when it came back plain.
    public let language: String?
    public let lines: [[CodeRun]]

    public init(language: String? = nil, lines: [[CodeRun]]) {
        self.language = language
        self.lines = lines
    }
}

/// A pending dialog the core recognized as a file review: what the session state's `review` says.
public struct FileReview: Codable, Sendable, Hashable {
    public let path: String
    public let language: String?

    /// The answers, as option values every reader of pi's file review format understands.
    public static let accept = "Accept"
    public static let reject = "Reject"
}

/// A file change's diff: a pending review's (`session.file_review`) or an `edit` or `write` call's (`session.tool_diff`).
public struct FileDiff: Decodable, Sendable, Hashable {
    public enum Diff: Sendable, Hashable {
        /// Both versions of the whole file were known: each line highlighted as part of its version.
        case files([DiffLine])
        /// They weren't: each replacement's own text, highlighted by itself.
        case hunks([Hunk])
    }

    public enum DiffLine: Sendable, Hashable {
        case same(old: Int, new: Int, runs: [CodeRun])
        case removed(old: Int, runs: [CodeRun])
        case added(new: Int, runs: [CodeRun])
        /// Unchanged lines left out.
        case gap(lines: Int)
    }

    public struct Hunk: Decodable, Sendable, Hashable {
        public let removed: HighlightedCode
        public let added: HighlightedCode
    }

    public let path: String
    public let language: String?
    public let diff: Diff

    enum CodingKeys: String, CodingKey {
        case path, language, diff
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        language = try container.decodeIfPresent(String.self, forKey: .language)
        diff = try container.decode(Diff.self, forKey: .diff)
    }
}

extension FileDiff.Diff: Decodable {
    private enum CodingKeys: String, CodingKey {
        case kind, lines, hunks
    }

    private enum Kind: String, Decodable {
        case files, hunks
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .files: self = .files(try container.decode([FileDiff.DiffLine].self, forKey: .lines))
        case .hunks: self = .hunks(try container.decode([FileDiff.Hunk].self, forKey: .hunks))
        }
    }
}

extension FileDiff.DiffLine: Decodable {
    private enum CodingKeys: String, CodingKey {
        case kind, old, new, runs, lines
    }

    private enum Kind: String, Decodable {
        case same, removed, added, gap
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .same:
            self = .same(
                old: try container.decode(Int.self, forKey: .old), new: try container.decode(Int.self, forKey: .new),
                runs: try container.decode([CodeRun].self, forKey: .runs))
        case .removed:
            self = .removed(
                old: try container.decode(Int.self, forKey: .old),
                runs: try container.decode([CodeRun].self, forKey: .runs)
            )
        case .added:
            self = .added(
                new: try container.decode(Int.self, forKey: .new),
                runs: try container.decode([CodeRun].self, forKey: .runs)
            )
        case .gap:
            self = .gap(lines: try container.decode(Int.self, forKey: .lines))
        }
    }
}
