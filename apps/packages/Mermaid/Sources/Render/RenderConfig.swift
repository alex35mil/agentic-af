import Foundation
import CoreGraphics

struct RenderConfig: Sendable {

    static let shared = RenderConfig()

    // MARK: - Node Padding

    var nodePaddingHorizontal: CGFloat = 20
    var nodePaddingVertical: CGFloat = 10
    var nodePaddingDiamondExtra: CGFloat = 24

    var nodePadding: CGSize {
        CGSize(width: nodePaddingHorizontal, height: nodePaddingVertical)
    }

    // MARK: - Font Sizes

    var fontSizeNodeLabel: CGFloat = 13
    var fontSizeEdgeLabel: CGFloat = 11
    var fontSizeGroupHeader: CGFloat = 12

    // MARK: - Font Weights

    var fontWeightNodeLabel: Int = 500
    var fontWeightEdgeLabel: Int = 400
    var fontWeightGroupHeader: Int = 600

    // MARK: - Stroke Widths

    var strokeWidthOuterBox: CGFloat = 1.0
    var strokeWidthInnerBox: CGFloat = 0.75
    var strokeWidthConnector: CGFloat = 1.0

    // MARK: - Arrow Head

    var arrowHeadWidth: CGFloat = 8.0
    var arrowHeadHeight: CGFloat = 5.0

    // MARK: - Spacing

    var groupHeaderContentPad: CGFloat = 12.0
    var subgraphPadding: CGFloat = 24
    var nodeSpacing: CGFloat = 28
    var layerSpacing: CGFloat = 48
    var graphPadding: CGFloat = 40

    // MARK: - Text Rendering

    var textBaselineShiftEm: CGFloat = 0.35

    // MARK: - Minimum Sizes

    var minimumNodeWidth: CGFloat = 60
    var minimumNodeHeight: CGFloat = 36
    var statePseudostateSize: CGFloat = 28

    // MARK: - Shape-specific

    var cylinderEllipseRadius: CGFloat = 7
    var subroutineInset: CGFloat = 8
    var asymmetricIndent: CGFloat = 12
    var doubleCircleGap: CGFloat = 5

    // MARK: - Edge Labels

    var edgeLabelPadding: CGFloat = 8
    var edgeLabelCornerRadius: CGFloat = 2
    var edgeLabelBorderWidth: CGFloat = 1.0

    // MARK: - Sequence Diagram Constants

    var sequenceLoopH: CGFloat = 20
    var sequenceTabHeight: CGFloat = 18
    var sequenceFoldSize: CGFloat = 6

    // MARK: - Class Diagram Constants

    var classPadding: CGFloat = 40
    var classBoxPadX: CGFloat = 8
    var classHeaderBaseHeight: CGFloat = 32
    var classAnnotationHeight: CGFloat = 16
    var classMemberRowHeight: CGFloat = 20
    var classSectionPadY: CGFloat = 8
    var classEmptySectionHeight: CGFloat = 8
    var classMinWidth: CGFloat = 120
    var classMemberFontSize: CGFloat = 11
    var classMemberFontWeight: Int = 400
    var classNodeSpacing: CGFloat = 40
    var classLayerSpacing: CGFloat = 60

    // MARK: - ER Diagram Constants

    var erPadding: CGFloat = 40
    var erBoxPadX: CGFloat = 14
    var erHeaderHeight: CGFloat = 34
    var erRowHeight: CGFloat = 22
    var erMinWidth: CGFloat = 140
    var erAttrFontSize: CGFloat = 11

    // MARK: - Initialization

    init() {}

    // MARK: - Font Helpers

    func fontWeight(from weight: Int) -> BMFont.Weight {
        switch weight {
        case 100: return .ultraLight
        case 200: return .thin
        case 300: return .light
        case 400: return .regular
        case 500: return .medium
        case 600: return .semibold
        case 700: return .bold
        case 800: return .heavy
        case 900: return .black
        default: return .regular
        }
    }

    // Piton: every font is the diagram's family (`DiagramFonts.current`) at upstream's sizes and weights.

    func nodeLabelFont() -> BMFont {
        DiagramFonts.current.font(size: fontSizeNodeLabel, weight: fontWeightNodeLabel)
    }

    func edgeLabelFont() -> BMFont {
        DiagramFonts.current.font(size: fontSizeEdgeLabel, weight: fontWeightEdgeLabel)
    }

    func groupHeaderFont() -> BMFont {
        DiagramFonts.current.font(size: fontSizeGroupHeader, weight: fontWeightGroupHeader)
    }

    func estimateTextWidth(_ text: String, fontSize: CGFloat, fontWeight: Int) -> CGFloat {
        return original_src_text_metrics.measureTextWidth(text, fontSize: Double(fontSize), fontWeight: fontWeight)
    }

    func estimateMonoTextWidth(_ text: String, fontSize: CGFloat) -> CGFloat {
        CGFloat(DiagramFonts.current.monoWidth(text, size: fontSize))
    }
}
