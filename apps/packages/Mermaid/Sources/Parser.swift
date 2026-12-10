import Foundation
import ElkSwift

internal enum _ElkBridge {
    // Keeps explicit linkage to ElkSwift runtime.
    static var version: String { ElkSwift.version }
}

/// Reads a diagram's source: its first line decides the type. Piton: an unknown type, or no lines, is a
/// `MermaidError` instead of falling through to the flowchart parser.
enum MermaidParser {
    private static func _diagramLines(from source: String) -> [String] {
        source
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("%%") }
    }

    private static func _decodeXMLEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
         .replacingOccurrences(of: "&lt;", with: "<")
         .replacingOccurrences(of: "&gt;", with: ">")
         .replacingOccurrences(of: "&quot;", with: "\"")
         .replacingOccurrences(of: "&#39;", with: "'")
    }

    /// The header's first word, lowercased: `graph`, `sequencediagram`, `pie`, ...
    private static func _keyword(_ header: String) -> String {
        let word = header.prefix { !$0.isWhitespace && $0 != ";" }
        return word.lowercased()
    }

    static func parse(_ source: String) throws -> MermaidGraph {
        _ = _ElkBridge.version
        let decoded = _decodeXMLEntities(source)
        let lines = _diagramLines(from: decoded)
        guard let header = lines.first else { throw MermaidError.empty }

        switch _keyword(header) {
        case "sequencediagram":
            return MermaidGraph(type: .sequenceDiagram, payload: try parseSequenceDiagram(lines))
        case "classdiagram":
            return MermaidGraph(type: .classDiagram, payload: try parseClassDiagram(lines))
        case "erdiagram":
            return MermaidGraph(type: .erDiagram, payload: try parseErDiagram(lines))
        case "xychart", "xychart-beta":
            return MermaidGraph(type: .xyChart, payload: parseXYChart(lines))
        case "graph", "flowchart", "statediagram", "statediagram-v2":
            // Flowchart + stateDiagram-v2 share the same parser entry in the original TS.
            let parsed = try parseMermaid(decoded)
            let parsedType: DiagramType = header.lowercased().hasPrefix("statediagram") ? .stateDiagram : .flowchart
            return MermaidGraph(type: parsedType, payload: parsed.payload)
        default:
            throw MermaidError.unsupportedType(String(header.prefix { !$0.isWhitespace && $0 != ";" }))
        }
    }
}
