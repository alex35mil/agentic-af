import Foundation
import Testing

@testable import PitonKit

private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
}

/// `code.highlight`'s reply, as the daemon writes it: runs without a meaning leave it out.
@Test func decodesHighlightedCode() throws {
    let code = try decode(
        HighlightedCode.self,
        #"{"language": "rust", "lines": [[{"text": "fn", "meaning": "keyword"}, {"text": " x() {}"}], []]}"#)
    #expect(code.language == "rust")
    #expect(code.lines == [[CodeRun(text: "fn", meaning: .keyword), CodeRun(text: " x() {}")], []])
    let plain = try decode(HighlightedCode.self, #"{"lines": [[{"text": "main = 1"}]]}"#)
    #expect(plain.language == nil)
}

@Test func linesAreNumberedWhenAsked() {
    let code = HighlightedCode(lines: [[CodeRun(text: "a")], [CodeRun(text: "b")]])
    #expect(
        CodeRow.lines(code, numbered: true) == [
            .line(CodeLine(runs: [CodeRun(text: "a")], number: .one(1), change: .none)),
            .line(CodeLine(runs: [CodeRun(text: "b")], number: .one(2), change: .none)),
        ])
    #expect(CodeRow.lines(code).allSatisfy { if case .line(let l) = $0 { l.number == nil } else { false } })
}

/// A whole file's diff: each line with its old and new numbers, gaps kept.
@Test func aFilesDiffKeepsNumbersAndGaps() throws {
    let review = try decode(
        FileReviewDiff.self,
        #"""
        {"path": "/w/a.rs", "language": "rust", "diff": {"kind": "files", "lines": [
            {"kind": "gap", "lines": 4},
            {"kind": "same", "old": 5, "new": 5, "runs": [{"text": "// c", "meaning": "comment"}]},
            {"kind": "removed", "old": 6, "runs": [{"text": "a"}]},
            {"kind": "added", "new": 6, "runs": [{"text": "b"}]}
        ]}}
        """#)
    #expect(review.path == "/w/a.rs")
    #expect(review.language == "rust")
    #expect(
        CodeRow.diff(review.diff) == [
            .gap(lines: 4),
            .line(
                CodeLine(runs: [CodeRun(text: "// c", meaning: .comment)], number: .pair(old: 5, new: 5), change: .none)
            ),
            .line(CodeLine(runs: [CodeRun(text: "a")], number: .pair(old: 6, new: nil), change: .removed)),
            .line(CodeLine(runs: [CodeRun(text: "b")], number: .pair(old: nil, new: 6), change: .added)),
        ])
}

/// Each replacement's own text: its removed lines, then its added ones, unnumbered, hunks apart.
@Test func aHunksDiffListsEachReplacement() throws {
    let review = try decode(
        FileReviewDiff.self,
        #"""
        {"path": "/x", "diff": {"kind": "hunks", "hunks": [
            {"removed": {"lines": [[{"text": "a"}]]}, "added": {"lines": [[{"text": "b"}]]}},
            {"removed": {"lines": []}, "added": {"lines": [[{"text": "c"}]]}}
        ]}}
        """#)
    #expect(review.language == nil)
    #expect(
        CodeRow.diff(review.diff) == [
            .line(CodeLine(runs: [CodeRun(text: "a")], number: nil, change: .removed)),
            .line(CodeLine(runs: [CodeRun(text: "b")], number: nil, change: .added)),
            .gap(lines: 0),
            .line(CodeLine(runs: [CodeRun(text: "c")], number: nil, change: .added)),
        ])
}

/// The core marks a review in the session state; any other dialog has none.
@Test func dialogsCarryTheCoresReview() throws {
    let review = try decode(
        Dialog.self,
        #"{"id": "d1", "method": "select", "title": "{}", "options": ["Accept", "Reject"], "review": {"path": "/r/c.toml", "language": "toml"}}"#
    )
    #expect(review.review == FileReview(path: "/r/c.toml", language: "toml"))
    let plain = try decode(Dialog.self, #"{"id": "d2", "method": "select", "title": "Allow?", "options": ["Allow"]}"#)
    #expect(plain.review == nil)
}

@Test func codeRequestsEncode() {
    #expect(
        Request.codeHighlight(language: "rs", code: "x").json(id: "1")
            == .object([
                "id": .string("1"), "type": .string("code.highlight"), "language": .string("rs"), "code": .string("x"),
            ])
    )
    #expect(
        Request.codeHighlight(language: nil, code: "x").json(id: "2")
            == .object(["id": .string("2"), "type": .string("code.highlight"), "code": .string("x")]))
    #expect(
        Request.sessionFileReview(7, dialog: "d1").json(id: "3")
            == .object([
                "id": .string("3"), "type": .string("session.file_review"), "session": .integer(7),
                "dialog": .string("d1"),
            ]))
}
