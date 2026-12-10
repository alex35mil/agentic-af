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
#endif
