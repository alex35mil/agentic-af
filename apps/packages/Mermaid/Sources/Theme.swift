import Foundation
import CoreGraphics
#if targetEnvironment(macCatalyst)
import UIKit
#elseif canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public struct DiagramTheme: @unchecked Sendable, Equatable {
    public var background: BMColor
    public var foreground: BMColor
    public var line: BMColor?
    public var accent: BMColor?
    public var muted: BMColor?
    public var surface: BMColor?
    public var border: BMColor?
    /// Piton: the families its text is drawn and measured in, and its size.
    public var fonts: DiagramFonts
    /// Piton: the width of its boxes' outlines and its edges, in points as drawn.
    public var lineWidth: CGFloat

    /// When `true`, the diagram background is not filled — useful for overlay/compositing
    public var transparent: Bool

    public static func == (lhs: DiagramTheme, rhs: DiagramTheme) -> Bool {
        lhs.background.bmColorEquals(rhs.background) &&
        lhs.foreground.bmColorEquals(rhs.foreground) &&
        _optionalColorEquals(lhs.line, rhs.line) &&
        _optionalColorEquals(lhs.accent, rhs.accent) &&
        _optionalColorEquals(lhs.muted, rhs.muted) &&
        _optionalColorEquals(lhs.surface, rhs.surface) &&
        _optionalColorEquals(lhs.border, rhs.border) &&
        lhs.fonts == rhs.fonts &&
        lhs.lineWidth == rhs.lineWidth &&
        lhs.transparent == rhs.transparent
    }

    private static func _optionalColorEquals(_ a: BMColor?, _ b: BMColor?) -> Bool {
        switch (a, b) {
        case (.none, .none): return true
        case let (.some(a), .some(b)): return a.bmColorEquals(b)
        default: return false
        }
    }

    /// Creates a new diagram theme.
    ///
    /// Only `background` and `foreground` are required. All other colors are derived
    /// automatically by blending foreground into background at fixed ratios (see ``ColorMix``).
    /// Supply explicit overrides only when you need non-default palette values.
    ///
    /// - Parameters:
    ///   - background: Canvas background color.
    ///   - foreground: Primary text and label color.
    ///   - line: Edge/line color. Defaults to a 50% blend of foreground into background.
    ///   - accent: Arrow-head and highlight color. Defaults to foreground.
    ///   - muted: Secondary text color (edge labels). Defaults to a 40% blend.
    ///   - surface: Node fill color. Defaults to a 3% blend.
    ///   - border: Node stroke color. Defaults to a 20% blend.
    ///   - fonts: The families text is drawn and measured in, and its size. Defaults to the system's at 13 pt.
    ///   - lineWidth: The outlines' and edges' width as drawn. Defaults to 1.
    ///   - transparent: When `true`, renderers skip the background fill — useful for compositing.
    public init(
        background: BMColor,
        foreground: BMColor,
        line: BMColor? = nil,
        accent: BMColor? = nil,
        muted: BMColor? = nil,
        surface: BMColor? = nil,
        border: BMColor? = nil,
        fonts: DiagramFonts = .system,
        lineWidth: CGFloat = 1,
        transparent: Bool = false
    ) {
        self.background = background
        self.foreground = foreground
        self.line = line
        self.accent = accent
        self.muted = muted
        self.surface = surface
        self.border = border
        self.fonts = fonts
        self.lineWidth = lineWidth
        self.transparent = transparent
    }

    /// Create a copy with transparent background (no fill)
    func withTransparent(_ transparent: Bool = true) -> DiagramTheme {
        var copy = self
        copy.transparent = transparent
        return copy
    }

    // MARK: - Derived Colors

    func effectiveLine() -> BMColor { line ?? background.mixed(with: foreground, amount: ColorMix.line) }
    func effectiveAccent() -> BMColor { accent ?? foreground }
    func effectiveMuted() -> BMColor { muted ?? background.mixed(with: foreground, amount: ColorMix.textMuted) }
    func effectiveSurface() -> BMColor { surface ?? background.mixed(with: foreground, amount: ColorMix.nodeFill) }
    func effectiveBorder() -> BMColor { border ?? background.mixed(with: foreground, amount: ColorMix.nodeStroke) }

    func effectiveTextSecondary() -> BMColor {
        background.mixed(with: foreground, amount: ColorMix.textSec)
    }

    func effectiveTextFaint() -> BMColor {
        background.mixed(with: foreground, amount: ColorMix.textFaint)
    }

    func effectiveArrow() -> BMColor {
        accent ?? background.mixed(with: foreground, amount: ColorMix.arrow)
    }

    func effectiveInnerStroke() -> BMColor {
        background.mixed(with: foreground, amount: ColorMix.innerStroke)
    }

    func subgraphBackgroundColor() -> BMColor {
        background
    }

    func subgraphHeaderColor() -> BMColor {
        background.mixed(with: foreground, amount: ColorMix.groupHeader)
    }

    func keyBadgeColor() -> BMColor {
        background.mixed(with: foreground, amount: ColorMix.keyBadge)
    }

    // MARK: - Per-Element Colors

    func edgeColor(for style: EdgeStyle) -> BMColor {
        if let hex = style.color { return BMColor(hex: hex) }
        return effectiveLine()
    }

    func nodeFillColor(for inlineStyles: [String: String]) -> BMColor {
        if let fillHex = inlineStyles["fill"] { return BMColor(hex: fillHex) }
        return effectiveSurface()
    }

    func nodeStrokeColor(for inlineStyles: [String: String]) -> BMColor {
        if let strokeHex = inlineStyles["stroke"] { return BMColor(hex: strokeHex) }
        return effectiveBorder()
    }

    func nodeTextColor(for inlineStyles: [String: String]) -> BMColor {
        if let colorHex = inlineStyles["color"] { return BMColor(hex: colorHex) }
        return foreground
    }

    func nodeFillColor(for node: MermaidNode) -> BMColor {
        nodeFillColor(for: node.inlineStyles)
    }

    func nodeStrokeColor(for node: MermaidNode) -> BMColor {
        nodeStrokeColor(for: node.inlineStyles)
    }

    func nodeTextColor(for node: MermaidNode) -> BMColor {
        nodeTextColor(for: node.inlineStyles)
    }
}
