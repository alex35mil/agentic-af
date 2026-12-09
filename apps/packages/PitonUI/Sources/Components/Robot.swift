import SwiftUI

/// The agent's mark: Material Design Icons' `robot` (`nf-md-robot`, U+F06A9, the icon pi.nvim shows), drawn from
/// Pictogrammers' `svg/robot.svg` path unchanged, on its 24-point grid. Apache 2.0: the notice is `Robot-LICENSE.md`
/// beside this file, shipped as a resource.
struct RobotShape: Shape {
    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 24
        var path = Path()
        // M12,2A2,2 0 0,1 14,4C14,4.74 13.6,5.39 13,5.73V7H14A7,7 0 0,1 21,14H22A1,1 0 0,1 23,15V18A1,1 0 0,1 22,19
        // H21V20A2,2 0 0,1 19,22H5A2,2 0 0,1 3,20V19H2A1,1 0 0,1 1,18V15A1,1 0 0,1 2,14H3A7,7 0 0,1 10,7H11V5.73
        // C10.4,5.39 10,4.74 10,4A2,2 0 0,1 12,2
        path.move(to: CGPoint(x: 12, y: 2))
        path.addArc(
            center: CGPoint(x: 12, y: 4), radius: 2, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        path.addCurve(
            to: CGPoint(x: 13, y: 5.73), control1: CGPoint(x: 14, y: 4.74), control2: CGPoint(x: 13.6, y: 5.39))
        path.addLine(to: CGPoint(x: 13, y: 7))
        path.addLine(to: CGPoint(x: 14, y: 7))
        path.addArc(
            center: CGPoint(x: 14, y: 14), radius: 7, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false
        )
        path.addLine(to: CGPoint(x: 22, y: 14))
        path.addArc(
            center: CGPoint(x: 22, y: 15), radius: 1, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false
        )
        path.addLine(to: CGPoint(x: 23, y: 18))
        path.addArc(
            center: CGPoint(x: 22, y: 18), radius: 1, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: CGPoint(x: 21, y: 19))
        path.addLine(to: CGPoint(x: 21, y: 20))
        path.addArc(
            center: CGPoint(x: 19, y: 20), radius: 2, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: CGPoint(x: 5, y: 22))
        path.addArc(
            center: CGPoint(x: 5, y: 20), radius: 2, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false
        )
        path.addLine(to: CGPoint(x: 3, y: 19))
        path.addLine(to: CGPoint(x: 2, y: 19))
        path.addArc(
            center: CGPoint(x: 2, y: 18), radius: 1, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false
        )
        path.addLine(to: CGPoint(x: 1, y: 15))
        path.addArc(
            center: CGPoint(x: 2, y: 15), radius: 1, startAngle: .degrees(180), endAngle: .degrees(270),
            clockwise: false)
        path.addLine(to: CGPoint(x: 3, y: 14))
        path.addArc(
            center: CGPoint(x: 10, y: 14), radius: 7, startAngle: .degrees(180), endAngle: .degrees(270),
            clockwise: false)
        path.addLine(to: CGPoint(x: 11, y: 7))
        path.addLine(to: CGPoint(x: 11, y: 5.73))
        path.addCurve(to: CGPoint(x: 10, y: 4), control1: CGPoint(x: 10.4, y: 5.39), control2: CGPoint(x: 10, y: 4.74))
        path.addArc(
            center: CGPoint(x: 12, y: 4), radius: 2, startAngle: .degrees(180), endAngle: .degrees(270),
            clockwise: false)
        path.closeSubpath()
        // The eyes: M7.5,13A2.5,2.5 … (a circle at 7.5,15.5) and M16.5,13A2.5,2.5 … (at 16.5,15.5), cut out (even-odd).
        path.addEllipse(in: CGRect(x: 5, y: 13, width: 5, height: 5))
        path.addEllipse(in: CGRect(x: 14, y: 13, width: 5, height: 5))
        return path.applying(
            CGAffineTransform(translationX: rect.midX - 12 * scale, y: rect.midY - 12 * scale).scaledBy(
                x: scale, y: scale))
    }
}

/// A symbol a component shows: an SF Symbol, by name, or the agent's robot. `view(size:weight:)` draws it at `size`
/// points, in the foreground style.
enum PitonSymbol {
    case system(String)
    case robot

    @ViewBuilder func view(size: CGFloat, weight: Font.Weight = .regular) -> some View {
        switch self {
        case .system(let name): Image(systemName: name).font(.system(size: size, weight: weight))
        // Lifted by 2 of its 24 units: its weight sits low (a thin antenna over a heavy body), so centered it reads
        // lower than a system symbol beside the same text (checked rendered, next to `ellipsis.bubble`).
        case .robot: RobotMark(size: size).offset(y: -size * 2 / 24)
        }
    }
}

/// The robot at `size` points, in the foreground style.
struct RobotMark: View {
    let size: CGFloat

    var body: some View {
        RobotShape()
            .fill(.foreground, style: FillStyle(eoFill: true))
            .frame(width: size, height: size)
            .accessibilityLabel("Agent")
    }
}
