import SwiftUI

/// Choose one of a few options side by side: the chosen one raised on the track. Use it in place of a segmented
/// `Picker`; `options` pairs each value with its title.
struct PitonSegmented<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(Value, String)]
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, title in
                let chosen = value == selection
                Button {
                    selection = value
                } label: {
                    Text(title)
                        .font(theme.typography.content(.footnote))
                        .foregroundStyle(chosen ? theme.color("segmented.selected.text.color") : theme.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, theme.space.xs)
                        .padding(.horizontal, theme.space.s)
                        .background {
                            if chosen {
                                PitonShape(.s, in: theme).fill(theme.color("segmented.selected.background"))
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .padding(2)
        .pitonShape(.s, fill: theme.color("segmented.background"))
        .opacity(isEnabled ? 1 : theme.control.disabled)
        .animation(.snappy(duration: 0.15), value: selection)
    }
}
