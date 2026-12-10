import CoreGraphics
import Foundation

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The type a diagram draws and measures its text with (Piton: upstream drew with the system font at fixed sizes and
/// measured with a character-width estimate): the families, and how large. The diagram is laid out at upstream's sizes
/// and drawn scaled (`scale`), so its text, boxes, and room grow together. Weights stay the diagram's own. Layout and
/// drawing read it as `DiagramFonts.current`, set by `MermaidDiagram` for the call.
public struct DiagramFonts: Equatable, Sendable {
    /// A face: the system's, its monospaced one, or an installed family.
    public enum Face: Equatable, Sendable {
        case system
        case systemMono
        case family(String)
    }

    /// The labels' face.
    public var text: Face
    /// Class members' and ER attributes' face.
    public var mono: Face
    /// The node label size; every other text scales with it (an edge label is 11/13 of it, as upstream's 13 and 11).
    public var size: CGFloat

    /// Upstream's node label size, which its other sizes and room are relative to.
    public static let baseSize: CGFloat = 13

    public init(text: Face = .system, mono: Face = .systemMono, size: CGFloat = DiagramFonts.baseSize) {
        self.text = text
        self.mono = mono
        self.size = size
    }

    /// How much larger than upstream's the diagram is drawn.
    var scale: CGFloat { size > 0 && size.isFinite ? size / Self.baseSize : 1 }

    public static let system = DiagramFonts()

    @TaskLocal static var current = DiagramFonts.system

    /// The text family at `size` (upstream's: the drawing scales it), in a CSS weight (400 regular, 500 medium,
    /// 600 semibold, 700 bold).
    func font(size: CGFloat, weight: Int, italic: Bool = false) -> BMFont {
        let font = Self.font(text, size: size, weight: weight)
        return italic ? Self.italic(font) : font
    }

    /// The monospaced face at `size` (upstream's: the drawing scales it).
    func monoFont(size: CGFloat, italic: Bool = false) -> BMFont {
        let font = Self.font(mono, size: size, weight: 400)
        return italic ? Self.italic(font) : font
    }

    /// `face` at `size` and CSS `weight`; a family that isn't installed falls back to the system's face.
    private static func font(_ face: Face, size: CGFloat, weight: Int) -> BMFont {
        switch face {
        case .system:
            return BMFont.systemFont(ofSize: size, weight: Self.weight(weight))
        case .systemMono:
            return BMFont.monospacedSystemFont(ofSize: size, weight: Self.weight(weight))
        case .family(let name):
            return family(name, size: size, weight: weight)
                ?? BMFont.systemFont(ofSize: size, weight: Self.weight(weight))
        }
    }

    /// `text`'s width in the text family.
    func width(_ text: String, size: CGFloat, weight: Int) -> Double {
        Self.width(text, font: font(size: size, weight: weight))
    }

    /// `text`'s width in the monospaced family.
    func monoWidth(_ text: String, size: CGFloat) -> Double {
        Self.width(text, font: monoFont(size: size))
    }

    private static func width(_ text: String, font: BMFont) -> Double {
        guard !text.isEmpty else { return 0 }
        let width = NSAttributedString(string: text, attributes: [.font: font]).size().width
        return width.isFinite ? Double(ceil(width)) : 0
    }

    private static func weight(_ css: Int) -> BMFont.Weight {
        switch css {
        case ..<150: return .ultraLight
        case ..<250: return .thin
        case ..<350: return .light
        case ..<450: return .regular
        case ..<550: return .medium
        case ..<650: return .semibold
        case ..<750: return .bold
        case ..<850: return .heavy
        default: return .black
        }
    }

    /// A family's member nearest `weight`, or nil when the family isn't installed.
    private static func family(_ name: String, size: CGFloat, weight: Int) -> BMFont? {
        #if canImport(UIKit)
        let descriptor = UIFontDescriptor(fontAttributes: [
            .family: name,
            .traits: [UIFontDescriptor.TraitKey.weight: Self.weight(weight)],
        ])
        let font = UIFont(descriptor: descriptor, size: size)
        return font.familyName == name ? font : nil
        #elseif canImport(AppKit)
        // The font manager's weights: 5 regular, 6 medium, 8 semibold, 9 bold.
        let managerWeight: Int
        switch weight {
        case ..<450: managerWeight = 5
        case ..<550: managerWeight = 6
        case ..<650: managerWeight = 8
        default: managerWeight = 9
        }
        return NSFontManager.shared.font(withFamily: name, traits: [], weight: managerWeight, size: size)
        #endif
    }

    private static func italic(_ font: BMFont) -> BMFont {
        #if canImport(UIKit)
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.traitItalic))
        else { return font }
        return UIFont(descriptor: descriptor, size: font.pointSize)
        #elseif canImport(AppKit)
        return NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        #endif
    }
}
