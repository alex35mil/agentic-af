#if os(macOS)
    import AppKit
    import Mermaid
    import Testing

    @testable import PitonUI

    /// Dragging the Inspector's diagram moves the view with the pointer, as a hand would: dragged left and up, the view
    /// shows more of the right and the bottom; it stops at the diagram's edges.
    @MainActor
    @Test func draggingTheDiagramPansIt() throws {
        let source =
            "graph LR\n" + (0..<12).map { "N\($0)[Node \($0)] --> N\($0 + 1)[Node \($0 + 1)]" }.joined(separator: "\n")
        let diagram = try MermaidDiagram(source: source, theme: DiagramTheme(background: .black, foreground: .white))
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.borderless], backing: .buffered,
            defer: false)
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        let canvas = PanningCanvas()
        canvas.show(diagram)
        canvas.frame = CGRect(origin: .zero, size: diagram.size)
        scroll.documentView = canvas
        window.contentView = scroll
        #expect(diagram.size.width > 400, "wider than the view, so it can pan")
        let clip = scroll.contentView
        #expect(clip.bounds.origin.x == 0)

        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        canvas.mouseDown(with: try event(.leftMouseDown, at: NSPoint(x: 300, y: 100)))
        canvas.mouseDragged(with: try event(.leftMouseDragged, at: NSPoint(x: 200, y: 100)))
        #expect(clip.bounds.origin.x == 100, "dragged 100 left: 100 more of the right shows")
        canvas.mouseDragged(with: try event(.leftMouseDragged, at: NSPoint(x: -100_000, y: 100)))
        #expect(clip.bounds.maxX == canvas.frame.width, "stops at the diagram's right edge")
        canvas.mouseUp(with: try event(.leftMouseUp, at: NSPoint(x: -100_000, y: 100)))
    }

    /// A diagram drawn into a small bitmap, to tell two looks apart.
    private func pixels(_ diagram: MermaidDiagram) -> [UInt8] {
        let width = 64
        let height = 64
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { buffer in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return }
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            diagram.draw(in: context)
        }
        return bytes
    }

    /// The Inspector opens a diagram at 1:1, the message's size, from its top-left corner, however wide it is; a redraw
    /// keeps a zoom; a pinch can zoom out to the whole diagram; a diagram smaller than the view sits in its middle.
    @MainActor
    @Test func theInspectorOpensADiagramAtItsNaturalSize() throws {
        let theme = DiagramTheme(background: .black, foreground: .white)
        let wide = try MermaidDiagram(
            source: "graph LR\n"
                + (0..<12).map { "N\($0)[Node \($0)] --> N\($0 + 1)[Node \($0 + 1)]" }
                .joined(separator: "\n"),
            theme: theme)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered,
            defer: false)
        let scroll = DiagramScroll(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = scroll
        let shown = ShownDiagram(source: "wide", drawn: wide, inset: 10)
        scroll.show(shown)
        scroll.layoutSubtreeIfNeeded()
        #expect(scroll.magnification == 1, "at the message's size, not fitted")
        #expect(scroll.contentView.bounds.origin.x == 0, "from its left edge: \(scroll.contentView.bounds)")
        #expect(scroll.minMagnification < 1, "a pinch can zoom out to the whole diagram")

        scroll.magnification = 2
        scroll.show(ShownDiagram(source: "wide", drawn: wide, inset: 10))
        #expect(scroll.magnification == 2, "a redraw keeps the zoom")
        // A new look of the same size (the appearance changed): drawn with it, the zoom kept.
        let recolored = try MermaidDiagram(
            source: "graph LR\n"
                + (0..<12).map { "N\($0)[Node \($0)] --> N\($0 + 1)[Node \($0 + 1)]" }
                .joined(separator: "\n"),
            theme: DiagramTheme(background: .white, foreground: .black))
        #expect(recolored.size == wide.size)
        scroll.show(ShownDiagram(source: "wide", drawn: recolored, inset: 10))
        let canvas = try #require(scroll.documentView as? PanningCanvas)
        let drawnNow = try #require(canvas.diagram)
        #expect(pixels(drawnNow) == pixels(recolored), "the canvas draws the new look")
        #expect(pixels(drawnNow) != pixels(wide))
        #expect(scroll.magnification == 2, "a new look keeps the zoom")

        let small = try MermaidDiagram(source: "graph LR\nA --> B", theme: theme)
        scroll.show(ShownDiagram(source: "small", drawn: small, inset: 10))
        scroll.layoutSubtreeIfNeeded()
        #expect(scroll.magnification == 1, "a new diagram opens at 1:1 again")
        let document = try #require(scroll.documentView).frame
        let visible = scroll.contentView.bounds
        #expect(
            abs(visible.midX - document.midX) < 1 && abs(visible.midY - document.midY) < 1,
            "centered: \(visible) over \(document)")
    }
#endif
