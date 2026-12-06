import SwiftUI

#if os(macOS)
    import AppKit
#endif

/// Piton's text field: the theme's field surface and shape, with a focus ring while it has focus. `axis: .vertical`
/// grows with its text (`lines` bounds it), then scrolls (`scrollsOverflow`). Monospaced with `mono`, for patterns and
/// commands.
struct PitonTextField: View {
    let placeholder: String
    @Binding var text: String
    var axis: Axis = .horizontal
    var lines: ClosedRange<Int> = 1...1
    var mono = false
    @FocusState private var focused: Bool
    @Environment(\.theme) private var theme

    init(
        _ placeholder: String, text: Binding<String>, axis: Axis = .horizontal, lines: ClosedRange<Int> = 1...1,
        mono: Bool = false
    ) {
        self.placeholder = placeholder
        _text = text
        self.axis = axis
        self.lines = lines
        self.mono = mono
    }

    var body: some View {
        TextField(placeholder, text: $text, axis: axis)
            .lineLimit(lines)
            .textFieldStyle(.plain)
            .font(mono ? theme.typography.data(.callout) : theme.typography.content())
            .foregroundStyle(theme.text)
            .focused($focused)
            .scrollsOverflow(axis == .vertical)
            .fieldSurface(focused: focused)
    }
}

/// A search field: a magnifier, the query, and a clear button once there's text. The selector's and menus' field. It
/// has focus while `focus` is `equals`. The placeholder is drawn here, not by the field: AppKit's own moves a point or
/// two when the field takes focus.
struct PitonSearchField<Focus: Hashable>: View {
    let placeholder: String
    @Binding var text: String
    var focus: FocusState<Focus>.Binding
    let equals: Focus
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: theme.space.s) {
            Image(systemName: "magnifyingglass").foregroundStyle(theme.dim)
            TextField("", text: $text, prompt: nil)
                .accessibilityLabel(placeholder)
                .textFieldStyle(.plain)
                .font(theme.typography.content())
                .foregroundStyle(theme.text)
                .focused(focus, equals: equals)
                .background(alignment: .leading) {
                    if text.isEmpty {
                        Text(placeholder)
                            .font(theme.typography.content())
                            .foregroundStyle(theme.dim)
                            .lineLimit(1)
                            .allowsHitTesting(false)
                    }
                }
            if !text.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { text = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(theme.dim)
            }
        }
    }
}

extension View {
    /// The field surface: the field's background and shape, its border, and the focus ring while `focused`.
    func fieldSurface(focused: Bool) -> some View {
        modifier(FieldSurface(focused: focused))
    }

    /// A vertical text field whose text is taller than its line limit scrolls with the trackpad and the mouse wheel. On
    /// the Mac the field has no scroll view, so nothing in it takes a scroll and the one behind it (the conversation)
    /// moves instead; this scrolls the field's text while the pointer is over it, and leaves a scroll alone when the
    /// text fits. iOS fields scroll by drag already.
    @ViewBuilder
    func scrollsOverflow(_ active: Bool = true) -> some View {
        #if os(macOS)
            if active {
                background(OverflowScroll())
            } else {
                self
            }
        #else
            self
        #endif
    }
}

#if os(macOS)
    /// A view behind the field that watches the window's scroll events while it's in a window. An event over it scrolls
    /// the text view's clip under the pointer: the field editor's, there while the field is edited (on the Mac an
    /// enabled prompt box always is). An unedited field has no field editor and draws its text from the top.
    private struct OverflowScroll: NSViewRepresentable {
        func makeNSView(context: Context) -> MonitorView { MonitorView() }
        func updateNSView(_ view: MonitorView, context: Context) {}

        final class MonitorView: NSView {
            private var monitor: Any?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
                guard let window else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self, weak window] event in
                    guard let self, let window, event.window === window else { return event }
                    let handled = MainActor.assumeIsolated { self.scroll(event, in: window) }
                    return handled ? nil : event
                }
            }

            override func removeFromSuperview() {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
                super.removeFromSuperview()
            }

            /// Clicks pass through to the field: the view only watches scrolls.
            override func hitTest(_ point: NSPoint) -> NSView? { nil }

            /// Scrolls the text under the pointer by the event, clamped to its top and bottom. Taken (true) whenever the
            /// text overflows, at an edge too, as a nested scroll view does, so a swipe over the field doesn't carry on
            /// into the conversation; passed on when the pointer isn't over the field, the text fits, or the scroll
            /// isn't vertical.
            private func scroll(_ event: NSEvent, in window: NSWindow) -> Bool {
                let location = event.locationInWindow
                guard event.scrollingDeltaY != 0, bounds.contains(convert(location, from: nil)),
                    let content = window.contentView,
                    let hit = content.hitTest(content.superview?.convert(location, from: nil) ?? location),
                    let clip = Self.textClip(above: hit), let text = clip.documentView as? NSTextView
                else { return false }
                let furthest = text.frame.height - clip.bounds.height
                guard furthest > 0 else { return false }
                // A trackpad's deltas are points; a mouse wheel's are lines.
                let delta =
                    event.hasPreciseScrollingDeltas
                    ? event.scrollingDeltaY
                    : event.scrollingDeltaY * (text.font.map { NSLayoutManager().defaultLineHeight(for: $0) } ?? 16)
                let y = min(max(clip.bounds.origin.y - delta, 0), furthest)
                if y != clip.bounds.origin.y {
                    clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
                }
                return true
            }

            /// The clip view of the text view `view` is in: the hit view itself is the text view, or a view inside it.
            private static func textClip(above view: NSView) -> NSClipView? {
                var current: NSView? = view
                while let next = current {
                    if let clip = next as? NSClipView, clip.documentView is NSTextView { return clip }
                    current = next.superview
                }
                return nil
            }
        }
    }
#endif

private struct FieldSurface: ViewModifier {
    let focused: Bool
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, theme.length("field.padding.horizontal"))
            .padding(.vertical, theme.length("field.padding.vertical"))
            .pitonShape(
                .s, fill: theme.color("field.background"),
                border: focused ? theme.color("field.focused.border.color") : theme.color("field.border.color"),
                borderWidth: focused ? theme.length("field.focused.border.width") : nil)
    }
}
