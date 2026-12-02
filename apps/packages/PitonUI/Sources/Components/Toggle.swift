import SwiftUI

/// An on/off switch drawn from the theme: its track's off and on colors, a knob. A toggle style:
/// `Toggle("Keep Mac awake", isOn: $on).toggleStyle(PitonToggle())`.
struct PitonToggle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Drawn(configuration: configuration)
    }

    private struct Drawn: View {
        let configuration: Configuration
        @Environment(\.theme) private var theme
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let width = theme.length("toggle.width")
            let height = theme.length("toggle.height")
            let inset: CGFloat = 2
            HStack(spacing: theme.space.m) {
                configuration.label
                Spacer(minLength: 0)
                Capsule()
                    .fill(
                        configuration.isOn
                            ? theme.color("toggle.on.background") : theme.color("toggle.off.background")
                    )
                    .frame(width: width, height: height)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle()
                            .fill(theme.color("toggle.knob.color"))
                            .padding(inset)
                            .shadow(color: .black.opacity(0.2), radius: 1, y: 1)
                    }
                    .animation(.snappy(duration: 0.15), value: configuration.isOn)
                    .onTapGesture { configuration.isOn.toggle() }
                    .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
            }
            .opacity(isEnabled ? 1 : theme.control.disabled)
        }
    }
}
