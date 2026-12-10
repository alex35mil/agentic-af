// Ported from original/src/sequence/parser.ts
import Foundation
import ElkSwift

struct SequenceDiagram: Sendable {
    var actors: [SequenceActor]
    var messages: [SequenceMessage]
    var blocks: [SequenceBlock]
    var notes: [SequenceNote]
}

struct SequenceActor: Sendable {
    var id: String
    var label: String
    var type: String
}

struct SequenceMessage: Sendable {
    var from: String
    var to: String
    var label: String
    var lineStyle: String
    var arrowHead: String
    var activate: Bool
    var deactivate: Bool
}

struct SequenceBlockDivider: Sendable {
    var index: Int
    var label: String
}

struct SequenceBlock: Sendable {
    var type: String
    var label: String
    var startIndex: Int
    var endIndex: Int
    var dividers: [SequenceBlockDivider]
}

struct SequenceNote: Sendable {
    var actorIds: [String]
    var text: String
    var position: String
    var afterIndex: Int
}

struct PositionedSequenceDiagram: Sendable {
    var width: Double
    var height: Double
    var actors: [PositionedSequenceActor]
    var lifelines: [SequenceLifeline]
    var messages: [PositionedSequenceMessage]
    var activations: [SequenceActivation]
    var blocks: [PositionedSequenceBlock]
    var notes: [PositionedSequenceNote]
}

struct PositionedSequenceActor: Sendable {
    var id: String
    var label: String
    var type: String
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

struct SequenceLifeline: Sendable {
    var actorId: String
    var x: Double
    var topY: Double
    var bottomY: Double
}

struct PositionedSequenceMessage: Sendable {
    var from: String
    var to: String
    var label: String
    var lineStyle: String
    var arrowHead: String
    var x1: Double
    var x2: Double
    var y: Double
    var isSelf: Bool
}

struct SequenceActivation: Sendable {
    var actorId: String
    var x: Double
    var topY: Double
    var bottomY: Double
    var width: Double
}

struct PositionedSequenceBlockDivider: Sendable {
    var y: Double
    var label: String
}

struct PositionedSequenceBlock: Sendable {
    var type: String
    var label: String
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var dividers: [PositionedSequenceBlockDivider]
}

struct PositionedSequenceNote: Sendable {
    var text: String
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var position: String
    var actors: [String]
}

enum SequenceParserError: Error, LocalizedError {
    case invalidHeader(expected: String, found: String)

    var errorDescription: String? {
        switch self {
        case let .invalidHeader(expected, found):
            return "Invalid sequence diagram header. Expected '\(expected)', found '\(found)'."
        }
    }
}

private struct _OpenBlock {
    var type: String
    var label: String
    var startIndex: Int
    var dividers: [SequenceBlockDivider]
}

func parseSequenceDiagram(_ lines: [String]) throws -> SequenceDiagram {
    try _parseSequenceDiagramEntry(lines)
}

private func _parseSequenceDiagramEntry(_ lines: [String]) throws -> SequenceDiagram {
    guard let header = lines.first else {
        return SequenceDiagram(actors: [], messages: [], blocks: [], notes: [])
    }

    if header.range(of: #"^sequencediagram\s*$"#, options: [.regularExpression, .caseInsensitive]) == nil {
        throw SequenceParserError.invalidHeader(expected: "sequenceDiagram", found: header)
    }

    var diagram = SequenceDiagram(actors: [], messages: [], blocks: [], notes: [])
    var actorIds = Set<String>()
    var blockStack: [_OpenBlock] = []

    if lines.count <= 1 {
        return diagram
    }

    for rawLine in lines.dropFirst() {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty {
            continue
        }

        if let m = _match(#"^(participant|actor)\s+(\S+?)(?:\s+as\s+(.+))?$"#, line) {
            let type = m[1].lowercased()
            let id = m[2]
            let label = _normalizeBrTags((m.count > 3 ? m[3] : "").isEmpty ? id : m[3])
            if !actorIds.contains(id) {
                actorIds.insert(id)
                diagram.actors.append(SequenceActor(id: id, label: label, type: type))
            }
            continue
        }

        if let m = _match(#"^Note\s+(left of|right of|over)\s+([^:]+):\s*(.+)$"#, line, caseInsensitive: true) {
            let positionRaw = m[1].lowercased()
            let actorTokens = m[2].split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            let text = _brTagsToNewlines(m[3].trimmingCharacters(in: .whitespacesAndNewlines))
            for id in actorTokens where !id.isEmpty {
                _ensureActor(&diagram, &actorIds, id)
            }
            let pos: String = positionRaw == "left of" ? "left" : (positionRaw == "right of" ? "right" : "over")
            diagram.notes.append(
                SequenceNote(
                    actorIds: actorTokens,
                    text: text,
                    position: pos,
                    afterIndex: diagram.messages.count - 1
                )
            )
            continue
        }

        if let m = _match(#"^(loop|alt|opt|par|critical|break|rect)\s*(.*)$"#, line) {
            blockStack.append(
                _OpenBlock(
                    type: m[1],
                    label: _normalizeBrTags(m[2].trimmingCharacters(in: .whitespacesAndNewlines)),
                    startIndex: diagram.messages.count,
                    dividers: []
                )
            )
            continue
        }

        if let m = _match(#"^(else|and)\s*(.*)$"#, line), !blockStack.isEmpty {
            _ = m[1]
            blockStack[blockStack.count - 1].dividers.append(
                SequenceBlockDivider(
                    index: diagram.messages.count,
                    label: _normalizeBrTags(m[2].trimmingCharacters(in: .whitespacesAndNewlines))
                )
            )
            continue
        }

        if line == "end", !blockStack.isEmpty {
            let completed = blockStack.removeLast()
            diagram.blocks.append(
                SequenceBlock(
                    type: completed.type,
                    label: completed.label,
                    startIndex: completed.startIndex,
                    endIndex: max(diagram.messages.count - 1, completed.startIndex),
                    dividers: completed.dividers
                )
            )
            continue
        }

        if let msg = _parseSequenceMessage(line) {
            _ensureActor(&diagram, &actorIds, msg.from)
            _ensureActor(&diagram, &actorIds, msg.to)
            diagram.messages.append(msg)
            continue
        }
    }

    return diagram
}

private func _parseSequenceMessage(_ line: String) -> SequenceMessage? {
    if let m = _match(#"^(\S+?)\s*(--?>?>|--?[)x]|--?>>|--?>)\s*([+-]?)(\S+?)\s*:\s*(.+)$"#, line) {
        return _buildMessage(from: m[1], arrow: m[2], activation: m[3], to: m[4], label: m[5])
    }
    if let m = _match(#"^(\S+?)\s*(->>|-->>|-\)|--\)|-x|--x|->|-->)\s*([+-]?)(\S+?)\s*:\s*(.+)$"#, line) {
        return _buildMessage(from: m[1], arrow: m[2], activation: m[3], to: m[4], label: m[5])
    }
    return nil
}

private func _buildMessage(from: String, arrow: String, activation: String, to: String, label: String) -> SequenceMessage {
    let lineStyle = arrow.hasPrefix("--") ? "dashed" : "solid"
    let arrowHead = (arrow.contains(">>") || arrow.contains("x")) ? "filled" : "open"
    return SequenceMessage(
        from: from,
        to: to,
        label: _normalizeBrTags(label.trimmingCharacters(in: .whitespacesAndNewlines)),
        lineStyle: lineStyle,
        arrowHead: arrowHead,
        activate: activation == "+",
        deactivate: activation == "-"
    )
}

private func _ensureActor(_ diagram: inout SequenceDiagram, _ actorIds: inout Set<String>, _ id: String) {
    if actorIds.contains(id) {
        return
    }
    actorIds.insert(id)
    diagram.actors.append(SequenceActor(id: id, label: id, type: "participant"))
}

private func _normalizeBrTags(_ text: String) -> String {
    text.replacingOccurrences(of: #"<br\s*/?>"#, with: "<br>", options: [.regularExpression, .caseInsensitive])
}

private func _brTagsToNewlines(_ text: String) -> String {
    text.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
}

private func _match(_ pattern: String, _ text: String, caseInsensitive: Bool = false) -> [String]? {
    let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
    guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
        return nil
    }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    guard let match = regex.firstMatch(in: text, options: [], range: range) else {
        return nil
    }
    var out: [String] = []
    out.reserveCapacity(match.numberOfRanges)
    for idx in 0..<match.numberOfRanges {
        let r = match.range(at: idx)
        if let rr = Range(r, in: text) {
            out.append(String(text[rr]))
        } else {
            out.append("")
        }
    }
    return out
}

class original_src_sequence_parser {
    init() {}

    // Marker to keep transpiled outputs linked to elk-swift runtime.
    static let __elkVersion = ElkSwift.version

    // Export inventory from TypeScript source:
    // - export function parseSequenceDiagram
    static func parseSequenceDiagram(_ lines: [String]) throws -> SequenceDiagram {
        try _parseSequenceDiagramEntry(lines)
    }
}
