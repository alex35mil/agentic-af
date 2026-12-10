import Foundation

/// An agent message's text as Markdown blocks, worked out once when the text changes (`ItemDisplay`), never in a view's
/// `body`. The text is split into top-level segments (`MarkdownSegment`), each parsed on its own, so a message that grows
/// by a delta parses only the segments that changed: the last one, as a rule. Foundation's parser
/// (`AttributedString(markdown:)`, full syntax) reads each segment; fenced code at the top level never goes through it.
public struct MarkdownDocument: Sendable, Hashable {
    /// What a single newline inside a paragraph is.
    public enum Breaks: Sendable, Hashable {
        /// A space, as CommonMark reads it: the agent's text.
        case soft
        /// A line break: a user's prompt, typed with Enter as a new line.
        case hard
    }

    /// The blocks, in order.
    public let blocks: [MarkdownBlock]
    private let parsed: [Parsed]
    /// How many segments this document parsed itself rather than reusing: what a streaming delta costs.
    let parsedCount: Int

    /// One segment and its blocks, as parsed while it was open (the last segment of a message still streaming) or not.
    private struct Parsed: Sendable, Hashable {
        let segment: MarkdownSegment
        let open: Bool
        let blocks: [MarkdownBlock]

        /// The same blocks, now open or not. A top-level fence whose closing fence arrived stays closed.
        func reopened(_ open: Bool) -> Parsed {
            switch segment {
            case .fence(_, _, let closed):
                Parsed(segment: segment, open: open, blocks: blocks.map { $0.closingCode(closed || !open) })
            case .markdown: Parsed(segment: segment, open: open, blocks: blocks.map { $0.closingCode(!open) })
            }
        }
    }

    /// `text` as blocks. While `streaming`, code in the last segment counts as open (it may still grow), except a top-level
    /// fence whose closing fence arrived; everything else is closed, a fence never closed in a finished message too
    /// (CommonMark ends it with the text). `previous`, the same message's document before its text grew, lends the blocks
    /// of every segment that's unchanged.
    public init(_ text: String, streaming: Bool, breaks: Breaks = .soft, reusing previous: MarkdownDocument? = nil) {
        let segments = MarkdownSegment.split(text)
        var reusable: [MarkdownSegment: Parsed] = [:]
        for parsed in previous?.parsed ?? [] { reusable[parsed.segment] = parsed }
        var parsed: [Parsed] = []
        parsed.reserveCapacity(segments.count)
        var count = 0
        for (index, segment) in segments.enumerated() {
            let open = streaming && index == segments.count - 1
            if let kept = reusable[segment] {
                parsed.append(kept.open == open ? kept : kept.reopened(open))
            } else {
                count += 1
                parsed.append(
                    Parsed(segment: segment, open: open, blocks: Self.parse(segment, open: open, breaks: breaks)))
            }
        }
        self.parsed = parsed
        parsedCount = count
        blocks = parsed.flatMap(\.blocks)
    }

    /// Equal when they show the same: how much a document parsed itself doesn't count.
    public static func == (a: MarkdownDocument, b: MarkdownDocument) -> Bool {
        a.parsed == b.parsed
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(parsed)
    }

    private static func parse(_ segment: MarkdownSegment, open: Bool, breaks: Breaks) -> [MarkdownBlock] {
        switch segment {
        case .fence(let language, let code, let closed):
            return [.fenced(language: language, code: code, closed: closed || !open)]
        case .markdown(let text):
            let source =
                switch breaks {
                case .soft: text
                case .hard: hardBreaks(text)
                }
            guard let attributed = try? AttributedString(markdown: source, options: .init(interpretedSyntax: .full))
            else { return [.paragraph(AttributedString(text))] }
            return MarkdownTree(attributed).blocks(closed: !open)
        }
    }

    /// `text` with CommonMark's hard break (two trailing spaces) on every line, so each newline breaks the line. The
    /// parser drops them where a line ends a block (a heading, a table row, a paragraph's last line). Code keeps its
    /// lines as written: an indented code line (four spaces or a tab), and a fence inside a list or a quote, from its
    /// opening line to its closing one (a top-level fence never gets here: it's its own segment).
    private static func hardBreaks(_ text: String) -> String {
        var fence: (character: Character, length: Int)?
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            // The line past its quote markers and indentation: where a nested fence's marker would be.
            let content = line.drop { $0 == " " || $0 == ">" || $0 == "\t" }
            let mark = content.first.flatMap { $0 == "`" || $0 == "~" ? $0 : nil }
            let run = mark.map { mark in content.prefix { $0 == mark }.count } ?? 0
            if let open = fence {
                if mark == open.character, run >= open.length, content.dropFirst(run).allSatisfy(\.isWhitespace) {
                    fence = nil
                }
                return String(line)
            }
            if let mark, run >= 3 {
                fence = (mark, run)
                return String(line)
            }
            if line.hasPrefix("    ") || line.hasPrefix("\t") || line.allSatisfy(\.isWhitespace) { return String(line) }
            return line + "  "
        }.joined(separator: "\n")
    }
}

/// One block of a message. Inline text (`AttributedString`) keeps Foundation's inline intents (emphasis, strong,
/// strikethrough, code, line breaks) and links, for the view to style.
public enum MarkdownBlock: Sendable, Hashable {
    /// A heading, level 1 to 6.
    case heading(level: Int, text: AttributedString)
    case paragraph(AttributedString)
    case list(MarkdownList)
    case quote([MarkdownBlock])
    case table(MarkdownTable)
    case rule
    case code(MarkdownCode)
    /// A closed `mermaid` fence: drawn as a diagram. While it may still grow it's `.code`.
    case diagram(MarkdownDiagram)

    /// A fenced or indented code block: a diagram once a `mermaid` fence is closed, else code.
    static func fenced(language: String?, code: String, closed: Bool) -> MarkdownBlock {
        if closed, language?.lowercased() == MarkdownDiagram.language { return .diagram(MarkdownDiagram(source: code)) }
        return .code(MarkdownCode(language: language, code: code, closed: closed))
    }

    /// The block with its code (its own or nested) closed or open: a `mermaid` fence turns into a diagram as it closes,
    /// and back into code if it opens again.
    func closingCode(_ closed: Bool) -> MarkdownBlock {
        switch self {
        case .heading, .paragraph, .table, .rule: self
        case .code(let code): .fenced(language: code.language, code: code.code, closed: closed)
        case .diagram(let diagram): .fenced(language: MarkdownDiagram.language, code: diagram.source, closed: closed)
        case .quote(let blocks): .quote(blocks.map { $0.closingCode(closed) })
        case .list(let list):
            .list(
                MarkdownList(
                    kind: list.kind,
                    items: list.items.map {
                        MarkdownList.Item(task: $0.task, blocks: $0.blocks.map { $0.closingCode(closed) })
                    }))
        }
    }
}

/// A code block: fenced or indented. `closed` is false while it may still grow (its message is streaming it), so it isn't
/// highlighted yet.
public struct MarkdownCode: Sendable, Hashable {
    /// The fence's language, as written; nil for an indented block or a fence without one.
    public let language: String?
    public let code: String
    public let closed: Bool

    public init(language: String?, code: String, closed: Bool) {
        self.language = language
        self.code = code
        self.closed = closed
    }
}

/// A Mermaid diagram's source: a closed fence whose language is `mermaid` (any case). Identified by its source (the
/// viewer presents one).
public struct MarkdownDiagram: Sendable, Hashable, Identifiable {
    public var id: String { source }

    /// How a diagram shows: its drawing, or its Mermaid source as code. A message's block and the Inspector each show
    /// one, and toggle between them.
    public enum Page: Sendable, Hashable {
        case drawing, source

        /// The other page: what a toggle shows next.
        public var toggled: Page {
            switch self {
            case .drawing: .source
            case .source: .drawing
            }
        }
    }

    /// The fence language that marks a diagram, lowercased.
    static let language = "mermaid"

    public let source: String

    public init(source: String) {
        self.source = source
    }
}

public struct MarkdownList: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// Numbered from `start`.
        case ordered(start: Int)
        case unordered
    }

    /// A task list item's box.
    public enum Task: Sendable, Hashable {
        case none, open, done
    }

    public struct Item: Sendable, Hashable {
        public let task: Task
        public let blocks: [MarkdownBlock]

        public init(task: Task, blocks: [MarkdownBlock]) {
            self.task = task
            self.blocks = blocks
        }
    }

    public let kind: Kind
    public let items: [Item]

    public init(kind: Kind, items: [Item]) {
        self.kind = kind
        self.items = items
    }
}

public struct MarkdownTable: Sendable, Hashable {
    public enum Alignment: Sendable, Hashable {
        case leading, center, trailing
    }

    /// Each column's alignment; every row has a cell per column (empty when the source had fewer).
    public let columns: [Alignment]
    public let header: [AttributedString]
    public let rows: [[AttributedString]]

    public init(columns: [Alignment], header: [AttributedString], rows: [[AttributedString]]) {
        self.columns = columns
        self.header = header
        self.rows = rows
    }
}

/// Foundation's parse as a tree: each run carries its block path (`presentationIntent`, innermost first), and runs of one
/// block are adjacent, so a run joins the last node at each level whose identity matches, or opens a new one.
private struct MarkdownTree {
    private final class Node {
        let kind: PresentationIntent.Kind
        var children: [Node] = []
        var text = AttributedString()

        init(_ kind: PresentationIntent.Kind) {
            self.kind = kind
        }
    }

    private var roots: [Node] = []

    init(_ attributed: AttributedString) {
        // The open path: each level's node and its identity.
        var path: [(identity: Int, node: Node)] = []
        // One slice per block (a run of one intent), not per inline run: slicing and appending is most of the cost.
        for (intent, range) in attributed.runs[\.presentationIntent] {
            guard let intent else { continue }
            let components = Array(intent.components.reversed())
            var depth = 0
            while depth < path.count, depth < components.count, path[depth].identity == components[depth].identity {
                depth += 1
            }
            path.removeSubrange(depth...)
            for component in components[depth...] {
                let node = Node(component.kind)
                if let parent = path.last?.node { parent.children.append(node) } else { roots.append(node) }
                path.append((component.identity, node))
            }
            var text = AttributedString(attributed[range])
            text.presentationIntent = nil
            path.last?.node.text.append(text)
        }
    }

    func blocks(closed: Bool) -> [MarkdownBlock] {
        roots.compactMap { Self.block($0, closed: closed) }
    }

    private static func block(_ node: Node, closed: Bool) -> MarkdownBlock? {
        switch node.kind {
        case .paragraph:
            return .paragraph(node.text)
        case .header(let level):
            return .heading(level: level, text: node.text)
        case .codeBlock(let language):
            var code = String(node.text.characters)
            if code.hasSuffix("\n") { code.removeLast() }
            return .fenced(language: language, code: code, closed: closed)
        case .blockQuote:
            return .quote(node.children.compactMap { block($0, closed: closed) })
        case .thematicBreak:
            return .rule
        case .orderedList, .unorderedList:
            let items = node.children.map { item($0, closed: closed) }
            let kind: MarkdownList.Kind
            if case .orderedList = node.kind {
                var start = 1
                if case .listItem(let ordinal)? = node.children.first?.kind { start = ordinal }
                kind = .ordered(start: start)
            } else {
                kind = .unordered
            }
            return .list(MarkdownList(kind: kind, items: items))
        case .table(let columns):
            return .table(table(node, columns: columns))
        case .listItem, .tableHeaderRow, .tableRow, .tableCell:
            // Only inside their containers.
            return nil
        @unknown default:
            return node.text.characters.isEmpty ? nil : .paragraph(node.text)
        }
    }

    /// A list item, with a leading `[ ] ` or `[x] ` in its first paragraph read as a task box.
    private static func item(_ node: Node, closed: Bool) -> MarkdownList.Item {
        var blocks = node.children.compactMap { block($0, closed: closed) }
        var task = MarkdownList.Task.none
        if case .paragraph(let text)? = blocks.first {
            let start = text.characters.prefix(4)
            let marker: MarkdownList.Task? =
                switch String(start) {
                case "[ ] ": .open
                case "[x] ", "[X] ": .done
                default: nil
                }
            if let marker {
                task = marker
                let rest = text.index(text.startIndex, offsetByCharacters: 4)
                blocks[0] = .paragraph(AttributedString(text[rest...]))
            }
        }
        return MarkdownList.Item(task: task, blocks: blocks)
    }

    private static func table(_ node: Node, columns: [PresentationIntent.TableColumn]) -> MarkdownTable {
        let alignments = columns.map { column -> MarkdownTable.Alignment in
            switch column.alignment {
            case .left: .leading
            case .center: .center
            case .right: .trailing
            @unknown default: .leading
            }
        }
        func cells(_ row: Node) -> [AttributedString] {
            var cells = Array(repeating: AttributedString(), count: alignments.count)
            for cell in row.children {
                if case .tableCell(let column) = cell.kind, cells.indices.contains(column) { cells[column] = cell.text }
            }
            return cells
        }
        var header = Array(repeating: AttributedString(), count: alignments.count)
        var rows: [[AttributedString]] = []
        for row in node.children {
            switch row.kind {
            case .tableHeaderRow: header = cells(row)
            case .tableRow: rows.append(cells(row))
            default: break
            }
        }
        return MarkdownTable(columns: alignments, header: header, rows: rows)
    }
}
