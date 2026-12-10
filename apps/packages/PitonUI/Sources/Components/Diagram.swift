import CoreGraphics
import Mermaid
import PitonKit

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// A Mermaid diagram as the theme draws it: laid out once per source and look, and kept (`DiagramLook.diagram`), so a
/// message built again, a scroll, or a redraw never lays it out again.
enum RenderedDiagram {
    /// Laid out: drawn at its natural size.
    case drawn(MermaidDiagram)
    /// Not drawable: its source shows as code, with the reason's note.
    case failed(DiagramFailure)
}

/// Why a diagram shows as code: the note in its header.
enum DiagramFailure: Equatable {
    case unsupported
    case unreadable

    init(_ error: MermaidError) {
        switch error {
        case .unsupportedType: self = .unsupported
        case .empty, .invalid: self = .unreadable
        }
    }

    var note: String {
        switch self {
        case .unsupported: "unsupported diagram type"
        case .unreadable: "couldn't draw diagram"
        }
    }
}

/// What a diagram draws with, built once per theme: the Mermaid theme from the theme's tokens (colors, the code voice for
/// all its text, as code blocks have, node labels at the footnote size with the rest in proportion, the border width),
/// and the diagrams laid out with it.
@MainActor
final class DiagramLook {
    let theme: Theme
    let typography: Typography
    let mermaid: DiagramTheme
    /// Each source's diagram, kept while the look stays (a theme change makes a new look): bounded, the oldest go first.
    private var kept: [String: RenderedDiagram] = [:]
    private var order: [String] = []
    private static let limit = 200

    init(theme: Theme, typography: Typography) {
        self.theme = theme
        self.typography = typography
        mermaid = DiagramTheme(
            background: theme.platformColor("color.surface.base"),
            foreground: theme.platformColor("color.text.primary"),
            line: theme.platformColor("color.text.tertiary"),
            accent: theme.platformColor("color.accent.fg"),
            muted: theme.platformColor("color.text.secondary"),
            surface: theme.platformColor("color.surface.raised"),
            border: theme.platformColor("color.border"),
            fonts: DiagramFonts(
                text: typography.codeFace, mono: typography.codeFace,
                size: typography.platformData(.footnote).pointSize),
            lineWidth: theme.borderWidth,
            transparent: true)
    }

    /// `source` laid out with this look: the kept one when it was laid out before.
    func diagram(_ source: String) -> RenderedDiagram {
        if let rendered = kept[source] { return rendered }
        let rendered: RenderedDiagram
        do {
            rendered = .drawn(try MermaidDiagram(source: source, theme: mermaid))
        } catch let error as MermaidError {
            rendered = .failed(DiagramFailure(error))
        } catch {
            rendered = .failed(.unreadable)
        }
        kept[source] = rendered
        order.append(source)
        if order.count > Self.limit { kept[order.removeFirst()] = nil }
        return rendered
    }

    private static var last: DiagramLook?

    /// The look for a theme, built once while the theme stays.
    static func cached(theme: Theme, typography: Typography) -> DiagramLook {
        if let last, last.theme == theme, last.typography == typography { return last }
        let look = DiagramLook(theme: theme, typography: typography)
        last = look
        return look
    }
}
