import Foundation

/// One row of the code view: a line of runs, or unchanged lines a diff left out.
public enum CodeRow: Sendable, Hashable {
    case line(CodeLine)
    case gap(lines: Int)

    /// Code's lines, numbered from 1 when `numbered`.
    public static func lines(_ code: HighlightedCode, numbered: Bool = false) -> [CodeRow] {
        code.lines.enumerated().map { index, runs in
            .line(CodeLine(runs: runs, number: numbered ? .one(index + 1) : nil, change: .none))
        }
    }

    /// A file review's diff: a whole file's lines with their old and new numbers, or each replacement's removed then
    /// added lines, unnumbered.
    public static func diff(_ diff: FileReviewDiff.Diff) -> [CodeRow] {
        switch diff {
        case .files(let lines):
            return lines.map { line in
                switch line {
                case .same(let old, let new, let runs):
                    .line(CodeLine(runs: runs, number: .pair(old: old, new: new), change: .none))
                case .removed(let old, let runs):
                    .line(CodeLine(runs: runs, number: .pair(old: old, new: nil), change: .removed))
                case .added(let new, let runs):
                    .line(CodeLine(runs: runs, number: .pair(old: nil, new: new), change: .added))
                case .gap(let lines):
                    .gap(lines: lines)
                }
            }
        case .hunks(let hunks):
            return hunks.enumerated().flatMap { index, hunk in
                let separator: [CodeRow] = index == 0 ? [] : [.gap(lines: 0)]
                return separator
                    + hunk.removed.lines.map { .line(CodeLine(runs: $0, number: nil, change: .removed)) }
                    + hunk.added.lines.map { .line(CodeLine(runs: $0, number: nil, change: .added)) }
            }
        }
    }
}

public struct CodeLine: Sendable, Hashable {
    /// A line's number: in one text, or a diff's old and new (nil on the side that lacks it).
    public enum Number: Sendable, Hashable {
        case one(Int)
        case pair(old: Int?, new: Int?)
    }

    public enum Change: Sendable, Hashable {
        case none, added, removed
    }

    public let runs: [CodeRun]
    public let number: Number?
    public let change: Change

    public init(runs: [CodeRun], number: Number?, change: Change) {
        self.runs = runs
        self.number = number
        self.change = change
    }
}
