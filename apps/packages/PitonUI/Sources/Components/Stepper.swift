import SwiftUI

/// A whole number changed a step at a time (1 unless `step` says): its value and unit between − and + icon buttons,
/// drawn from the theme. Use it in place of `Stepper`. A button is disabled at its end of `range`; the whole control
/// dims when disabled.
/// VoiceOver reads and adjusts it as a system stepper.
struct PitonStepper: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    let step: Int
    /// After the number: `pt`.
    var unit: String?
    /// What VoiceOver calls it.
    let label: String
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    init(_ label: String, value: Binding<Int>, in range: ClosedRange<Int>, step: Int = 1, unit: String? = nil) {
        self.label = label
        _value = value
        self.range = range
        self.step = step
        self.unit = unit
    }

    var body: some View {
        HStack(spacing: theme.space.s) {
            Button("Decrease", systemImage: "minus") { value = max(value - step, range.lowerBound) }
                .buttonStyle(PitonButton(.icon, size: .s))
                .disabled(value <= range.lowerBound)
            Text(unit.map { "\(value) \($0)" } ?? "\(value)")
                .font(theme.typography.data(.footnote))
                .foregroundStyle(theme.text)
                .monospacedDigit()
                .frame(minWidth: theme.typography.points(.body) * 2.5)
                // The buttons fade themselves (`PitonButton`); the value fades with them.
                .opacity(isEnabled ? 1 : theme.control.disabled)
            Button("Increase", systemImage: "plus") { value = min(value + step, range.upperBound) }
                .buttonStyle(PitonButton(.icon, size: .s))
                .disabled(value >= range.upperBound)
        }
        .accessibilityRepresentation {
            Stepper(label, value: $value, in: range, step: step)
        }
    }
}
