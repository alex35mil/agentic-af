// Ported from original/src/styles.ts
import Foundation
import ElkSwift

class original_src_styles {
    init() {}

    static let __elkVersion = ElkSwift.version

    struct FontSizes: Sendable {
        var nodeLabel: Double
        var edgeLabel: Double
        var groupHeader: Double

        init(nodeLabel: Double, edgeLabel: Double, groupHeader: Double) {
            self.nodeLabel = nodeLabel
            self.edgeLabel = edgeLabel
            self.groupHeader = groupHeader
        }
    }

    struct FontWeights: Sendable {
        var nodeLabel: Int
        var edgeLabel: Int
        var groupHeader: Int

        init(nodeLabel: Int, edgeLabel: Int, groupHeader: Int) {
            self.nodeLabel = nodeLabel
            self.edgeLabel = edgeLabel
            self.groupHeader = groupHeader
        }
    }

    struct NodePadding: Sendable {
        var horizontal: Double
        var vertical: Double
        var diamondExtra: Double

        init(horizontal: Double, vertical: Double, diamondExtra: Double) {
            self.horizontal = horizontal
            self.vertical = vertical
            self.diamondExtra = diamondExtra
        }
    }

    struct StrokeWidths: Sendable {
        var outerBox: Double
        var innerBox: Double
        var connector: Double

        init(outerBox: Double, innerBox: Double, connector: Double) {
            self.outerBox = outerBox
            self.innerBox = innerBox
            self.connector = connector
        }
    }

    struct ArrowHead: Sendable {
        var width: Double
        var height: Double

        init(width: Double, height: Double) {
            self.width = width
            self.height = height
        }
    }

    static let MONO_FONT = "'JetBrains Mono'"
    static let MONO_FONT_STACK = "\(MONO_FONT), 'SF Mono', 'Fira Code', ui-monospace, monospace"

    static let FONT_SIZES = FontSizes(nodeLabel: 13, edgeLabel: 11, groupHeader: 12)
    static let FONT_WEIGHTS = FontWeights(nodeLabel: 500, edgeLabel: 400, groupHeader: 600)

    static let GROUP_HEADER_CONTENT_PAD: Double = 12
    static let NODE_PADDING = NodePadding(horizontal: 20, vertical: 10, diamondExtra: 24)
    static let STROKE_WIDTHS = StrokeWidths(outerBox: 1, innerBox: 0.75, connector: 1)

    static let TEXT_BASELINE_SHIFT = "0.35em"
    static let ARROW_HEAD = ArrowHead(width: 8, height: 5)

    static func estimateTextWidth(_ text: String, _ fontSize: Double, _ fontWeight: Int) -> Double {
        original_src_text_metrics.measureTextWidth(text, fontSize: fontSize, fontWeight: fontWeight)
    }

    /// Piton: measured in the diagram's monospaced family (`DiagramFonts.current`).
    static func estimateMonoTextWidth(_ text: String, _ fontSize: Double) -> Double {
        DiagramFonts.current.monoWidth(text, size: CGFloat(fontSize))
    }
}
