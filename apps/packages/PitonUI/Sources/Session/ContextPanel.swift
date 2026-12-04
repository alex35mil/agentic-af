import PitonKit
import SwiftUI

/// What's around a session: its tracker item, pull requests, changes, and so on (#514). Until then, a placeholder
/// card at the very top of the panel's column, where the conversation's visible area starts under the toolbar.
struct ContextPanel: View {
    let session: SessionKey
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.xs) {
            SectionLabel("Context", color: theme.secondary)
            Text("The session's tracker item, pull requests, and changes will show here.")
                .font(theme.typography.content(.callout))
                .foregroundStyle(theme.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pitonCard()
        // No inset above: it starts where the conversation's area does. The history's inset on the far side; its own
        // cards' inset is the gap on this side.
        .padding(.trailing, theme.space.l)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}
