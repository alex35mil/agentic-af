#if os(macOS)
    import AppKit
    import Foundation
    import Mermaid
    import Testing

    @testable import PitonKit
    @testable import PitonUI

    /// What holds a block: counts the vertical scrolls that reach it.
    @MainActor
    private final class Holder: NSView {
        var scrolls = 0
        override func scrollWheel(with event: NSEvent) { scrolls += 1 }
    }

    @MainActor
    private func verticalScroll(in window: NSWindow) throws -> NSEvent {
        let event = try #require(
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: -40, wheel2: 0, wheel3: 0))
        return try #require(NSEvent(cgEvent: event))
    }

    @MainActor
    private func highlighter() -> CodeHighlighter {
        CodeHighlighter(
            Store(
                endpoint: .remote(url: URL(string: "ws://127.0.0.1:1")!), client: "tests", device: .mac,
                unsent: .memory))
    }

    /// A vertical scroll over a code block (over its header, over its code, and from the code's text view up) goes to
    /// what holds the block, once: the block and its code handed it to each other until the stack ran out.
    @MainActor
    @Test func aVerticalScrollLeavesACodeBlock() throws {
        let theme = Theme(Theme.builtIn, appearance: .dark)
        let look = CodeBlockLook(theme: theme, typography: theme.typography)
        let code = MarkdownCode(language: "swift", code: "let a = 1", closed: true)
        let block = CodeBlockView(code: code, look: look, highlighter: highlighter())
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 600, height: 200), styleMask: [.borderless], backing: .buffered,
            defer: false)
        let holder = Holder(frame: window.contentLayoutRect)
        window.contentView = holder
        holder.addSubview(block)
        block.frame = CGRect(x: 0, y: 0, width: 500, height: look.height(code))
        block.layoutSubtreeIfNeeded()
        let event = try verticalScroll(in: window)
        #expect(SidewaysScroll.isVertical(event))
        block.scrollWheel(with: event)
        #expect(holder.scrolls == 1)
        // From inside: the code's own scroll view, as the text view under the pointer forwards it.
        let inner = try #require(block.subviews.compactMap { $0 as? CodeBody }.first?.subviews.first as? NSScrollView)
        inner.scrollWheel(with: event)
        #expect(holder.scrolls == 2)
    }

    /// The same over a diagram on its Source page, whose code is a block inside the block.
    @MainActor
    @Test func aVerticalScrollLeavesADiagramShowingItsSource() throws {
        let theme = Theme(Theme.builtIn, appearance: .dark)
        let look = CodeBlockLook(theme: theme, typography: theme.typography)
        let diagram = MarkdownDiagram(source: "graph TD\n A --> B")
        let drawn = try MermaidDiagram(
            source: diagram.source, theme: DiagramTheme(background: .black, foreground: .white))
        let block = DiagramBlockView(
            diagram: diagram, drawn: drawn, page: .source, look: look, highlighter: highlighter(),
            actions: .init(open: .none, show: { _ in }))
        let holder = Holder(frame: CGRect(x: 0, y: 0, width: 600, height: 300))
        holder.addSubview(block)
        block.frame = CGRect(
            x: 0, y: 0, width: 500, height: DiagramBlockView.height(diagram, drawn: drawn, page: .source, look: look))
        block.layoutSubtreeIfNeeded()
        let window = NSWindow(
            contentRect: holder.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = holder
        let event = try verticalScroll(in: window)
        block.scrollWheel(with: event)
        #expect(holder.scrolls == 1)
        let source = try #require(block.subviews.compactMap { $0 as? CodeBody }.first)
        source.scrollWheel(with: event)
        #expect(holder.scrolls == 2)
    }
#endif
