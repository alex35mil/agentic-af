import CoreGraphics
import Foundation

/// The layout functions' options: the upstream port's, of which this package reads none.
typealias RenderOptions = original_src_types.RenderOptions

/// Why a diagram can't be drawn.
public enum MermaidError: Error, Equatable, Sendable {
    /// The source has no diagram: no lines, or only comments.
    case empty
    /// The source's first line names a diagram type this renderer doesn't draw (pie, gantt, mindmap, ...).
    case unsupportedType(String)
    /// The source is a supported type but can't be read or laid out.
    case invalid(String)
}

/// A diagram parsed and laid out, ready to draw at its natural size: laid out at upstream's sizes, drawn scaled to the
/// theme's (`DiagramFonts.scale`).
public struct MermaidDiagram: @unchecked Sendable {
    /// Its size in points as drawn, its padding included.
    public let size: CGSize
    /// Its size as laid out, before the theme's scale.
    private let laidOut: CGSize
    private let positioned: PositionedGraph
    private let theme: DiagramTheme

    /// Parses and lays out `source` with `theme`'s fonts. Throws `MermaidError`.
    public init(source: String, theme: DiagramTheme) throws {
        let graph: MermaidGraph
        do {
            graph = try MermaidParser.parse(source)
        } catch let error as MermaidError {
            throw error
        } catch {
            throw MermaidError.invalid(String(describing: error))
        }
        do {
            positioned = try DiagramFonts.$current.withValue(theme.fonts) {
                try GraphLayout().layout(graph)
            }
        } catch {
            throw MermaidError.invalid(String(describing: error))
        }
        guard positioned.width.isFinite, positioned.height.isFinite, positioned.width > 0, positioned.height > 0 else {
            throw MermaidError.invalid("empty layout")
        }
        laidOut = CGSize(width: positioned.width, height: positioned.height)
        let scale = theme.fonts.scale
        size = CGSize(width: ceil(positioned.width * scale), height: ceil(positioned.height * scale))
        self.theme = theme
    }

    /// Draws the diagram into `context` at its origin, top-left first: the context must be flipped (y down), as a
    /// flipped view's or UIKit's is.
    public func draw(in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        let scale = theme.fonts.scale
        context.scaleBy(x: scale, y: scale)
        DiagramFonts.$current.withValue(theme.fonts) {
            DiagramRenderer(theme: theme).render(positioned, in: context, bounds: CGRect(origin: .zero, size: laidOut))
        }
    }
}
