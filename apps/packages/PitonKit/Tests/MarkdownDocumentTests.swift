import Foundation
import Testing

@testable import PitonKit

private func plain(_ text: AttributedString) -> String { String(text.characters) }

private func document(_ text: String, streaming: Bool = false) -> MarkdownDocument {
    MarkdownDocument(text, streaming: streaming)
}

/// Each block kind comes out as its own block, with its inline text.
@Test func markdownParsesEachBlockKind() throws {
    let text = """
        # Title

        Para *em* **strong** ~~gone~~ `code` [link](https://example.com)

        - one
        - two

        > quoted

        ---

        ```swift
        let x = 1
        ```

            indented
        """
    let blocks = document(text).blocks
    #expect(blocks.count == 7, "\(blocks)")
    guard case .heading(1, let title) = blocks[0],
        case .paragraph(let para) = blocks[1],
        case .list(let list) = blocks[2],
        case .quote(let quote) = blocks[3],
        case .rule = blocks[4],
        case .code(let fenced) = blocks[5],
        case .code(let indented) = blocks[6]
    else {
        Issue.record("unexpected blocks: \(blocks)")
        return
    }
    #expect(plain(title) == "Title")
    #expect(plain(para) == "Para em strong gone code link")
    #expect(para.runs.contains { $0.link == URL(string: "https://example.com") })
    #expect(para.runs.contains { $0.inlinePresentationIntent?.contains(.strikethrough) == true })
    #expect(para.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
    #expect(list.kind == .unordered && list.items.count == 2)
    #expect(quote.count == 1)
    #expect(fenced == MarkdownCode(language: "swift", code: "let x = 1", closed: true))
    #expect(indented == MarkdownCode(language: nil, code: "indented", closed: true))
}

/// Ordered lists keep their start, nested lists nest, and task items read their box.
@Test func markdownListsNestAndKeepNumbersAndTasks() throws {
    let blocks = document("3. three\n4. four\n   - inner\n\n- [ ] todo\n- [x] done\n").blocks
    guard case .list(let ordered) = blocks.first, case .list(let tasks) = blocks.last, blocks.count == 2 else {
        Issue.record("unexpected blocks: \(blocks)")
        return
    }
    #expect(ordered.kind == .ordered(start: 3))
    guard case .list(let inner) = ordered.items[1].blocks.last else {
        Issue.record("no nested list: \(ordered.items[1].blocks)")
        return
    }
    #expect(inner.kind == .unordered && inner.items.count == 1)
    #expect(tasks.items.map(\.task) == [.open, .done])
    guard case .paragraph(let first) = tasks.items[0].blocks.first else { throw Unexpected() }
    #expect(plain(first) == "todo", "the box isn't part of the text")
}

/// A table keeps each column's alignment, its header, and its rows, padded to the columns.
@Test func markdownTablesKeepAlignment() throws {
    let blocks = document("| L | C | R |\n|:--|:-:|--:|\n| a | b | c |\n| d |\n").blocks
    guard case .table(let table) = blocks.first else {
        Issue.record("unexpected blocks: \(blocks)")
        return
    }
    #expect(table.columns == [.leading, .center, .trailing])
    #expect(table.header.map(plain) == ["L", "C", "R"])
    #expect(table.rows.map { $0.map(plain) } == [["a", "b", "c"], ["d", "", ""]])
}

/// A soft break is a space; a hard break is a line break.
@Test func markdownKeepsLineBreaks() throws {
    let blocks = document("soft\nline\\\nhard").blocks
    guard case .paragraph(let text) = blocks.first else { throw Unexpected() }
    #expect(plain(text) == "soft line\nhard")
}

/// A top-level fence closes when its closing fence arrives; a blank line inside it doesn't end it.
@Test func markdownFencesKnowWhetherTheyClosed() throws {
    guard case .code(let open)? = document("```rust\nfn a() {}\n\nfn b() {}", streaming: true).blocks.last else {
        throw Unexpected()
    }
    #expect(open == MarkdownCode(language: "rust", code: "fn a() {}\n\nfn b() {}", closed: false))
    guard case .code(let closed)? = document("```rust\nfn a() {}\n```", streaming: true).blocks.last else {
        throw Unexpected()
    }
    #expect(closed.closed, "a closed fence is closed even at the end of a streaming message")
    guard case .code(let finished)? = document("```rust\nfn a() {}", streaming: false).blocks.last else {
        throw Unexpected()
    }
    #expect(finished.closed, "a fence never closed ends with a finished message's text")
    let streamed = document("```rust\nfn a() {}", streaming: true)
    guard
        case .code(let ended)? = MarkdownDocument("```rust\nfn a() {}", streaming: false, reusing: streamed).blocks.last
    else { throw Unexpected() }
    #expect(ended.closed, "the same, reusing the streamed document")
}

/// A delta parses only the segments that changed: the last one, as a rule.
@Test func markdownDeltasReuseUnchangedSegments() {
    let start = MarkdownDocument("# One\n\nTwo\n\n```swift\nlet a = 1\n```\n\nThr", streaming: true)
    #expect(start.parsedCount == 4)
    let grown = MarkdownDocument("# One\n\nTwo\n\n```swift\nlet a = 1\n```\n\nThree", streaming: true, reusing: start)
    #expect(grown.parsedCount == 1, "only the last segment parses again")
    let finished = MarkdownDocument(
        "# One\n\nTwo\n\n```swift\nlet a = 1\n```\n\nThree", streaming: false, reusing: grown)
    #expect(finished.parsedCount == 0, "finishing reuses every segment")
    #expect(finished == MarkdownDocument("# One\n\nTwo\n\n```swift\nlet a = 1\n```\n\nThree", streaming: false))
}

/// Code nested in a list item can't say whether it closed: in the last segment of a streaming message it's open, and
/// closed once the message finishes or another segment follows.
@Test func markdownNestedCodeIsOpenWhileStreaming() throws {
    let text = "1. Run:\n   ```bash\n   cargo build"
    func code(_ document: MarkdownDocument) -> MarkdownCode? {
        guard case .list(let list)? = document.blocks.first, case .code(let code)? = list.items.first?.blocks.last
        else { return nil }
        return code
    }
    let streaming = MarkdownDocument(text, streaming: true)
    #expect(code(streaming)?.closed == false)
    #expect(code(streaming)?.code == "cargo build")
    #expect(code(MarkdownDocument(text, streaming: false, reusing: streaming))?.closed == true)
    let followed = MarkdownDocument(text + "\n   ```\n\nDone.", streaming: true, reusing: streaming)
    #expect(code(followed)?.closed == true)
}

/// Growing a document by small deltas, reusing each step's document, gives what parsing the final text at once does.
@Test func markdownGrowingByDeltasMatchesParsingOnce() {
    let text = """
        # Plan

        Some *text* with `code`.

        1. First
           ```swift
           let a = 1
           ```
        2. Second

        | a | b |
        |---|---|
        | 1 | 2 |

        ```python
        print("hi")

        print("again")
        ```

        > Done, see [docs](https://example.com).
        """
    var document: MarkdownDocument?
    var end = text.startIndex
    while end < text.endIndex {
        end = text.index(end, offsetBy: 7, limitedBy: text.endIndex) ?? text.endIndex
        document = MarkdownDocument(String(text[..<end]), streaming: true, reusing: document)
    }
    let finished = MarkdownDocument(text, streaming: false, reusing: document)
    #expect(finished.blocks == MarkdownDocument(text, streaming: false).blocks)
}

/// Segments split at blank lines before unindented lines, but not inside a fence, a list, or an item's indented lines.
@Test func markdownSegmentsSplitAtTopLevelBlocks() {
    let segments = MarkdownSegment.split("a\nb\n\n- x\n\n- y\n\n  more\n\n```\n\n```\nc")
    #expect(
        segments == [
            .markdown("a\nb\n\n"), .markdown("- x\n\n- y\n\n  more\n\n"), .fence(language: nil, code: "", closed: true),
            .markdown("c"),
        ])
}

/// A user's prompt keeps every newline as a line break; headings, tables, fences, and indented code come out as they
/// would without it, with no stray characters. The agent's text keeps a single newline a space.
@Test func hardBreaksKeepEveryNewline() throws {
    let text = "first\nsecond\n\n# Head\nafter\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n```\nx\ny\n```\n\n    indented"
    let hard = MarkdownDocument(text, streaming: false, breaks: .hard).blocks
    guard case .paragraph(let lines) = hard[0], case .heading(1, let head) = hard[1],
        case .paragraph(let after) = hard[2], case .table(let table) = hard[3], case .code(let fenced) = hard[4],
        case .code(let indented) = hard[5]
    else { throw Unexpected() }
    #expect(plain(lines) == "first\nsecond")
    #expect(plain(head) == "Head")
    #expect(plain(after) == "after")
    #expect(table.header.map(plain) == ["a", "b"])
    #expect(table.rows.map { $0.map(plain) } == [["1", "2"]])
    #expect(fenced.code == "x\ny")
    #expect(indented.code == "indented")
    guard case .paragraph(let soft) = MarkdownDocument("first\nsecond", streaming: false).blocks.first else {
        throw Unexpected()
    }
    #expect(plain(soft) == "first second")
    // A fence inside a list item keeps its lines as written: no trailing spaces in the code.
    let nested = MarkdownDocument("- step\n  ```\n  a\n  b\n  ```\n- next", streaming: false, breaks: .hard).blocks
    guard case .list(let list) = nested.first, case .code(let code)? = list.items.first?.blocks.last else {
        throw Unexpected()
    }
    #expect(code.code == "a\nb")
}

/// A closed `mermaid` fence is a diagram, at the top level, in a list, and in a quote, in any case; other languages and
/// indented code stay code.
@Test func markdownMermaidFencesAreDiagrams() throws {
    let text = """
        ```mermaid
        graph TD
         A --> B
        ```

        - item
          ```Mermaid
          sequenceDiagram
          ```

        > ```mermaid
        > erDiagram
        > ```

        ```swift
        let a = 1
        ```

            mermaid
        """
    let blocks = document(text).blocks
    guard case .diagram(let top) = blocks[0], case .list(let list) = blocks[1],
        case .diagram(let listed)? = list.items.first?.blocks.last, case .quote(let quoted) = blocks[2],
        case .diagram(let inQuote)? = quoted.first, case .code(let swift) = blocks[3],
        case .code(let indented) = blocks[4]
    else { throw Unexpected() }
    #expect(top.source == "graph TD\n A --> B")
    #expect(listed.source == "sequenceDiagram")
    #expect(inQuote.source == "erDiagram")
    #expect(swift.language == "swift")
    #expect(indented.language == nil)
}

/// A `mermaid` fence is code while it streams, a diagram once its closing fence arrives or the message ends, and the
/// reused segment follows.
@Test func markdownMermaidStreamsAsCode() throws {
    let open = MarkdownDocument("Look:\n\n```mermaid\ngraph TD\n A --> B", streaming: true)
    guard case .code(let code)? = open.blocks.last else { throw Unexpected() }
    #expect(code == MarkdownCode(language: "mermaid", code: "graph TD\n A --> B", closed: false))
    let closed = MarkdownDocument("Look:\n\n```mermaid\ngraph TD\n A --> B\n```", streaming: true, reusing: open)
    guard case .diagram(let diagram)? = closed.blocks.last else { throw Unexpected() }
    #expect(diagram.source == "graph TD\n A --> B")
    let ended = MarkdownDocument("Look:\n\n```mermaid\ngraph TD\n A --> B", streaming: false, reusing: open)
    #expect(ended.parsedCount == 0, "the segment is reused")
    guard case .diagram = ended.blocks.last else { throw Unexpected() }
}

/// A `mermaid` fence in a list stays code while its segment is the last of a streaming message, and becomes a diagram
/// when the next top-level block starts.
@Test func markdownNestedMermaidClosesWithItsSegment() throws {
    let text = "- Flow:\n  ```mermaid\n  graph TD\n   A --> B\n  ```"
    func nested(_ document: MarkdownDocument) -> MarkdownBlock? {
        guard case .list(let list)? = document.blocks.first else { return nil }
        return list.items.first?.blocks.last
    }
    let streaming = MarkdownDocument(text, streaming: true)
    guard case .code(let code)? = nested(streaming) else { throw Unexpected() }
    #expect(!code.closed)
    let followed = MarkdownDocument(text + "\n\nAfter.", streaming: true, reusing: streaming)
    guard case .diagram? = nested(followed) else { throw Unexpected() }
}

private struct Unexpected: Error {}
