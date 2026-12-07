import Foundation

/// One top-level part of a message's text that parses on its own: text added after it never changes it, so a streaming
/// message parses only its last segment again (`MarkdownDocument`). Fenced code at the top level is its own segment and
/// never goes through the Markdown parser: the scanner knows whether its fence closed.
///
/// A segment ends where a blank line is followed by an unindented line, or where a top-level fence opens. An unindented
/// list item after a blank line stays in a segment that started with a list item, so a loose list stays one list. An
/// indented line after a blank line continues the segment (a list item's next paragraph, indented code).
enum MarkdownSegment: Sendable, Hashable {
    /// Markdown for the parser.
    case markdown(String)
    /// A top-level fence: its language (the info string's first word), its code, and whether its closing fence arrived.
    case fence(language: String?, code: String, closed: Bool)

    /// Splits `text` into segments, in order.
    static func split(_ text: String) -> [MarkdownSegment] {
        var scanner = Scanner(text)
        return scanner.run()
    }

    private struct Scanner {
        let text: String
        var segments: [MarkdownSegment] = []
        /// Where the markdown segment being collected starts.
        var start: String.Index
        /// Whether that segment has a non-blank line yet, and whether its first one is a list item.
        var content = false
        var list = false
        var blankBefore = false

        init(_ text: String) {
            self.text = text
            start = text.startIndex
        }

        mutating func run() -> [MarkdownSegment] {
            var lineStart = text.startIndex
            var fence: Fence?
            while lineStart < text.endIndex {
                let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
                let next = lineEnd < text.endIndex ? text.index(after: lineEnd) : lineEnd
                let line = text[lineStart..<lineEnd]
                if let open = fence {
                    if open.closes(line) {
                        segments.append(
                            .fence(language: open.language, code: open.code(in: text, upTo: lineStart), closed: true))
                        fence = nil
                        start = next
                    }
                } else if let open = Fence(opening: line, codeStart: next) {
                    flush(upTo: lineStart)
                    fence = open
                } else if Self.isBlank(line) {
                    blankBefore = true
                } else {
                    if content, blankBefore, Self.indent(line) == 0, !(list && Self.isListItem(line)) {
                        flush(upTo: lineStart)
                    }
                    if !content {
                        content = true
                        list = Self.isListItem(line)
                    }
                    blankBefore = false
                }
                lineStart = next
            }
            if let open = fence {
                segments.append(
                    .fence(language: open.language, code: open.code(in: text, upTo: text.endIndex), closed: false))
            } else {
                flush(upTo: text.endIndex)
            }
            return segments
        }

        /// Ends the markdown segment being collected at `end`, when it has any content.
        private mutating func flush(upTo end: String.Index) {
            if content { segments.append(.markdown(String(text[start..<end]))) }
            start = end
            content = false
            blankBefore = false
        }

        static func isBlank(_ line: Substring) -> Bool { line.allSatisfy(\.isWhitespace) }

        static func indent(_ line: Substring) -> Int { line.prefix { $0 == " " || $0 == "\t" }.count }

        /// `-`, `*`, or `+`, or one to nine digits and `.` or `)`; then a space, a tab, or the line's end.
        static func isListItem(_ line: Substring) -> Bool {
            guard let first = line.first else { return false }
            let rest: Substring
            if "-*+".contains(first) {
                rest = line.dropFirst()
            } else {
                let digits = line.prefix { $0.isASCII && $0.isNumber }
                guard (1...9).contains(digits.count) else { return false }
                let marker = line.dropFirst(digits.count)
                guard let delimiter = marker.first, delimiter == "." || delimiter == ")" else { return false }
                rest = marker.dropFirst()
            }
            return rest.isEmpty || rest.first == " " || rest.first == "\t"
        }
    }

    /// An open top-level fence: three or more backticks or tildes at the line's start.
    private struct Fence {
        let character: Character
        let length: Int
        let language: String?
        let codeStart: String.Index

        init?(opening line: Substring, codeStart: String.Index) {
            guard let first = line.first, first == "`" || first == "~" else { return nil }
            let run = line.prefix { $0 == first }.count
            guard run >= 3 else { return nil }
            let info = line.dropFirst(run)
            // A backtick fence's info string can't hold a backtick (CommonMark): such a line is inline code.
            if first == "`", info.contains("`") { return nil }
            character = first
            length = run
            language = info.split(whereSeparator: \.isWhitespace).first.map(String.init)
            self.codeStart = codeStart
        }

        /// Up to three spaces, at least as many of the fence's character, and nothing else but whitespace.
        func closes(_ line: Substring) -> Bool {
            let indent = line.prefix { $0 == " " }.count
            guard indent <= 3 else { return false }
            let rest = line.dropFirst(indent)
            let run = rest.prefix { $0 == character }.count
            return run >= length && rest.dropFirst(run).allSatisfy(\.isWhitespace)
        }

        /// The code from the line after the opening fence up to `end`, without the newline before the closing fence.
        func code(in text: String, upTo end: String.Index) -> String {
            guard codeStart < end else { return "" }
            var code = text[codeStart..<end]
            if code.last == "\n" { code = code.dropLast() }
            return String(code)
        }
    }
}
