import PitonKit
import SwiftUI

extension View {
    /// The last settings change the host refused, as a banner over this page until the next change succeeds or the
    /// user dismisses it. Every settings page that writes to the host shows it.
    func settingsProblems(_ store: Store?) -> some View {
        modifier(SettingsProblems(store: store))
    }
}

private struct SettingsProblems: ViewModifier {
    let store: Store?
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .top, spacing: 0) {
            if let store, let problem = store.settingsProblem {
                PitonBanner("Couldn't change \(problem.key): \(problem.message)", role: .danger) {
                    store.settingsProblem = nil
                }
                .padding(.horizontal, theme.space.l)
                .padding(.vertical, theme.space.s)
                .background(theme.base)
            }
        }
    }
}
