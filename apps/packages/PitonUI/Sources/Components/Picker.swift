import SwiftUI

/// Choose one of a few values from a button showing the chosen one: Piton's picker, the options in a `PitonMenuList`
/// popover. `options` pairs each value with its title.
struct PitonPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(Value, String)]
    @State private var open = false
    @Environment(\.theme) private var theme

    var body: some View {
        Button {
            open = true
        } label: {
            HStack(spacing: theme.space.xs) {
                Text(options.first { $0.0 == selection }?.1 ?? "")
                    .font(theme.typography.content(.footnote))
                    .foregroundStyle(theme.accent.fg)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: theme.length("font.caption.size") * 0.8, weight: .semibold))
                    .foregroundStyle(theme.secondary)
            }
            .padding(.horizontal, theme.space.s)
            .padding(.vertical, theme.space.xs)
            .pitonShape(.s, fill: theme.raised)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            PitonMenuList(
                entries: options.map { value, title in
                    MenuEntry(
                        id: title, title: title, systemImage: value == selection ? "checkmark" : nil,
                        run: { selection = value })
                }, close: { open = false }
            )
            .presentationCompactAdaptation(.popover)
        }
    }
}
