#if canImport(AppKit)
    import AppKit
    import Testing

    @testable import Mermaid

    /// Labels draw upright in a flipped view, as the apps' views are: upstream drew them upside down there (it made its
    /// AppKit context with `flipped` set when the view's was). Compares the label's ink in its upper and lower halves:
    /// "T" upright has its bar on top.
    @MainActor
    @Test func mermaidLabelsAreUprightInAFlippedView() throws {
        final class Flipped: NSView {
            var diagram: MermaidDiagram?
            override var isFlipped: Bool { true }
            override func draw(_ dirtyRect: NSRect) {
                NSColor.black.setFill()
                bounds.fill()
                guard let context = NSGraphicsContext.current?.cgContext else { return }
                diagram?.draw(in: context)
            }
        }
        let theme = DiagramTheme(
            background: .black, foreground: .white, surface: .black, border: .black, transparent: true)
        let diagram = try MermaidDiagram(source: "graph LR\n A[TTTTTTTT]", theme: theme)
        let view = Flipped(frame: CGRect(origin: .zero, size: diagram.size))
        view.diagram = diagram
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        // The label's rows: the bright pixels' vertical extent, then the ink above and below its middle.
        var rows: [Int: Int] = [:]
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.brightnessComponent ?? 0) > 0.6 {
                rows[y, default: 0] += 1
            }
        }
        let top = try #require(rows.keys.min())
        let bottom = try #require(rows.keys.max())
        let middle = (top + bottom) / 2
        let upper = rows.filter { $0.key < middle }.values.reduce(0, +)
        let lower = rows.filter { $0.key > middle }.values.reduce(0, +)
        #expect(upper > lower, "a T's bar is at its top: \(upper) above the middle, \(lower) below")
    }
#endif
