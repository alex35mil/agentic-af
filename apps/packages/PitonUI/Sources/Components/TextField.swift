import SwiftUI

/// Piton's text field: the theme's field surface and shape, with a focus ring while it has focus. `axis: .vertical`
/// grows with its text (`lines` bounds it). Monospaced with `mono`, for patterns and commands.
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
}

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
