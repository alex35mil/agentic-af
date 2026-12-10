#if os(macOS)
    import AppKit
    import Mermaid
    import Testing

    @testable import PitonUI

    /// What holds the drawing: counts the mouse-downs that reach it (the message's text view, which starts a selection).
    @MainActor
    private final class Holder: NSView {
        var downs = 0
        override func mouseDown(with event: NSEvent) { downs += 1 }
    }

    /// A click on a message's diagram opens it; a drag across it doesn't, and goes on to the text to select, as it did
    /// before the drawing took clicks.
    @MainActor
    @Test func aClickOnTheDrawingOpensIt() throws {
        let diagram = try MermaidDiagram(
            source: "graph LR\n A --> B", theme: DiagramTheme(background: .black, foreground: .white))
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.borderless], backing: .buffered,
            defer: false)
        let canvas = ClickableCanvas()
        canvas.show(diagram)
        canvas.frame = CGRect(origin: .zero, size: diagram.size)
        let holder = Holder(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        holder.addSubview(canvas)
        window.contentView = holder
        var opened = 0
        canvas.click = { opened += 1 }

        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        canvas.mouseDown(with: try event(.leftMouseDown, at: NSPoint(x: 50, y: 50)))
        canvas.mouseUp(with: try event(.leftMouseUp, at: NSPoint(x: 52, y: 51)))
        #expect(opened == 1, "a click, with a little wobble")
        #expect(holder.downs == 0, "a click is the drawing's")
        canvas.mouseDown(with: try event(.leftMouseDown, at: NSPoint(x: 50, y: 50)))
        canvas.mouseDragged(with: try event(.leftMouseDragged, at: NSPoint(x: 52, y: 50)))
        #expect(holder.downs == 0, "still a click")
        canvas.mouseDragged(with: try event(.leftMouseDragged, at: NSPoint(x: 120, y: 50)))
        #expect(holder.downs == 1, "a drag: the mouse-down goes on to the text")
        canvas.mouseUp(with: try event(.leftMouseUp, at: NSPoint(x: 120, y: 50)))
        #expect(opened == 1, "a drag doesn't open it")
    }

    /// In a message's text, the pointer is a hand over a diagram's drawing (it opens on a click) and the I-beam over the
    /// text around it.
    @MainActor
    @Test func thePointerIsAHandOverTheDrawing() throws {
        let diagram = try MermaidDiagram(
            source: "graph LR\n A --> B", theme: DiagramTheme(background: .black, foreground: .white))
        let text = TextKitView.make()
        text.configure()
        text.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        let canvas = ClickableCanvas()
        canvas.show(diagram)
        canvas.frame = CGRect(x: 100, y: 100, width: diagram.size.width, height: diagram.size.height)
        text.addSubview(canvas)
        let window = NSWindow(
            contentRect: text.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = text
        #expect(text.cursor(at: NSPoint(x: 110, y: 110)) == .pointingHand)
        #expect(text.cursor(at: NSPoint(x: 10, y: 10)) == .iBeam)
    }
#endif
