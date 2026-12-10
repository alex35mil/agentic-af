// Ported from original/src/types.ts
import Foundation
import ElkSwift

class original_src_types {
    init() {}

    static let __elkVersion = ElkSwift.version

    enum Direction: String, Sendable {
        case TD
        case TB
        case LR
        case BT
        case RL
    }

    enum NodeShape: String, Sendable {
        case rectangle
        case rounded
        case diamond
        case stadium
        case circle
        case subroutine
        case doublecircle
        case hexagon
        case cylinder
        case asymmetric
        case trapezoid
        case trapezoidAlt = "trapezoid-alt"
        case stateStart = "state-start"
        case stateEnd = "state-end"
    }

    enum EdgeStyle: String, Sendable {
        case solid
        case dotted
        case thick
    }

    struct Point: Hashable, Sendable {
        var x: Double
        var y: Double

        init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }
    }

    struct MermaidNode: Sendable {
        var id: String
        var label: String
        var shape: NodeShape

        init(id: String, label: String, shape: NodeShape) {
            self.id = id
            self.label = label
            self.shape = shape
        }
    }

    struct MermaidEdge: Sendable {
        var source: String
        var target: String
        var label: String?
        var style: EdgeStyle
        var hasArrowStart: Bool
        var hasArrowEnd: Bool
        var inlineStyle: [String: String]?

        init(
            source: String,
            target: String,
            label: String? = nil,
            style: EdgeStyle,
            hasArrowStart: Bool,
            hasArrowEnd: Bool,
            inlineStyle: [String: String]? = nil
        ) {
            self.source = source
            self.target = target
            self.label = label
            self.style = style
            self.hasArrowStart = hasArrowStart
            self.hasArrowEnd = hasArrowEnd
            self.inlineStyle = inlineStyle
        }
    }

    final class MermaidSubgraph: @unchecked Sendable {
        var id: String
        var label: String
        var nodeIds: [String]
        var children: [MermaidSubgraph]
        var direction: Direction?

        init(
            id: String,
            label: String,
            nodeIds: [String],
            children: [MermaidSubgraph] = [],
            direction: Direction? = nil
        ) {
            self.id = id
            self.label = label
            self.nodeIds = nodeIds
            self.children = children
            self.direction = direction
        }
    }

    struct MermaidGraph: Sendable {
        var direction: Direction
        // Ordered node list to preserve TS Map insertion order.
        var nodesInOrder: [(id: String, node: MermaidNode)]
        var edges: [MermaidEdge]
        var subgraphs: [MermaidSubgraph]
        var classDefs: [String: [String: String]]
        var classAssignments: [String: String]
        var nodeStyles: [String: [String: String]]
        /// Maps edge indices (or -1 for 'default') to inline styles from `linkStyle` directives
        var linkStyles: [Int: [String: String]]

        init(
            direction: Direction,
            nodesInOrder: [(id: String, node: MermaidNode)],
            edges: [MermaidEdge],
            subgraphs: [MermaidSubgraph] = [],
            classDefs: [String: [String: String]] = [:],
            classAssignments: [String: String] = [:],
            nodeStyles: [String: [String: String]] = [:],
            linkStyles: [Int: [String: String]] = [:]
        ) {
            self.direction = direction
            self.nodesInOrder = nodesInOrder
            self.edges = edges
            self.subgraphs = subgraphs
            self.classDefs = classDefs
            self.classAssignments = classAssignments
            self.nodeStyles = nodeStyles
            self.linkStyles = linkStyles
        }

        var nodesById: [String: MermaidNode] {
            var map: [String: MermaidNode] = [:]
            for entry in nodesInOrder {
                map[entry.id] = entry.node
            }
            return map
        }
    }

    struct PositionedNode: Sendable {
        var id: String
        var label: String
        var shape: NodeShape
        var x: Double
        var y: Double
        var width: Double
        var height: Double
        var inlineStyle: [String: String]?

        init(
            id: String,
            label: String,
            shape: NodeShape,
            x: Double,
            y: Double,
            width: Double,
            height: Double,
            inlineStyle: [String: String]? = nil
        ) {
            self.id = id
            self.label = label
            self.shape = shape
            self.x = x
            self.y = y
            self.width = width
            self.height = height
            self.inlineStyle = inlineStyle
        }
    }

    struct PositionedEdge: Sendable {
        var source: String
        var target: String
        var label: String?
        var style: EdgeStyle
        var hasArrowStart: Bool
        var hasArrowEnd: Bool
        var points: [Point]
        var labelPosition: Point?
        var inlineStyle: [String: String]?

        init(
            source: String,
            target: String,
            label: String? = nil,
            style: EdgeStyle,
            hasArrowStart: Bool,
            hasArrowEnd: Bool,
            points: [Point],
            labelPosition: Point? = nil,
            inlineStyle: [String: String]? = nil
        ) {
            self.source = source
            self.target = target
            self.label = label
            self.style = style
            self.hasArrowStart = hasArrowStart
            self.hasArrowEnd = hasArrowEnd
            self.points = points
            self.labelPosition = labelPosition
            self.inlineStyle = inlineStyle
        }
    }

    struct RenderOptions: Sendable {
        var bg: String?
        var fg: String?
        var line: String?
        var accent: String?
        var muted: String?
        var surface: String?
        var border: String?
        var font: String?
        var padding: Double?
        var nodeSpacing: Double?
        var layerSpacing: Double?
        var componentSpacing: Double?
        var transparent: Bool?

        init(
            bg: String? = nil,
            fg: String? = nil,
            line: String? = nil,
            accent: String? = nil,
            muted: String? = nil,
            surface: String? = nil,
            border: String? = nil,
            font: String? = nil,
            padding: Double? = nil,
            nodeSpacing: Double? = nil,
            layerSpacing: Double? = nil,
            componentSpacing: Double? = nil,
            transparent: Bool? = nil
        ) {
            self.bg = bg
            self.fg = fg
            self.line = line
            self.accent = accent
            self.muted = muted
            self.surface = surface
            self.border = border
            self.font = font
            self.padding = padding
            self.nodeSpacing = nodeSpacing
            self.layerSpacing = layerSpacing
            self.componentSpacing = componentSpacing
            self.transparent = transparent
        }
    }
}
